const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const planaAvatar = "./assets/plana.png";

// 角色与会话（Phase 1）：三个会话 = 普拉娜私信 / 阿罗娜私信 / 三人群聊。
// 名字与头像来自 state.characters（PlanaDesktop/server.py 从 config.json 读），
// 配置读不到时用下面的兜底。
const CHARACTER_FALLBACKS = {
  plana: { display_name: "普拉娜", avatar: "plana.png" },
  arona: { display_name: "阿罗娜", avatar: "arona.png" },
};
const GROUP_CONVERSATION = "group";
let activeConversation =
  new URLSearchParams(location.search).get("conversation") ||
  localStorage.getItem("plana-active-conversation") ||
  "plana_dm";
let memoryCharacter = "plana";

// 当前对话 id（超级模式的"第一次警告"按会话分别记）
const CONVERSATION_ID = "plana";
const SUPER_WARN_KEY = `plana-super-warned-${CONVERSATION_ID}`;

// ---------------------------------------------------------------- 数据层 ----
// 所有数据来自 PlanaServer 的状态快照（runtime/state.py 写，server.py 的
// /api/state 读）。界面不再有任何硬编码的"演示数据"。

let state = {}; // /api/state
let journal = []; // /api/journal 增量
let memory = []; // /api/memory
let lastJournalId = "";
let lastSignature = "";
let lastChatCount = -1;
let lastChatShell = "";
let activeView = "presence";
// 便于调试/截图：?view=chat / presence / tasks …（默认仍是状态总览）
const _requestedView = new URLSearchParams(location.search).get("view");
if (
  [
    "presence",
    "tasks",
    "workspace",
    "inbox",
    "memory",
    "permissions",
    "activity",
    "chat",
  ].includes(_requestedView)
) {
  activeView = _requestedView;
}
let toastTimer;

async function api(path, options) {
  const response = await fetch(path, options);
  if (!response.ok) throw new Error(`${path} -> ${response.status}`);
  return response.json();
}

function sendCommand(payload) {
  return api("/api/command", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(payload),
  });
}

function toast(message) {
  const el = $("#toast");
  el.textContent = message;
  el.classList.add("show");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.classList.remove("show"), 2200);
}

function fmt(n) {
  const value = Number(n || 0);
  if (value >= 1e6) return `${(value / 1e6).toFixed(2)}M`;
  if (value >= 1e4) return `${(value / 1e3).toFixed(1)}k`;
  return String(value);
}

function clock(ts) {
  if (!ts) return "";
  const date = new Date(ts * 1000);
  return `${String(date.getHours()).padStart(2, "0")}:${String(date.getMinutes()).padStart(2, "0")}`;
}

// ---------------------------------------------------------------- 角色/会话 ----

function characterInfo(characterId) {
  const id = String(characterId || "plana").toLowerCase();
  const configured = (state.characters || {})[id] || {};
  const fallback = CHARACTER_FALLBACKS[id] || CHARACTER_FALLBACKS.plana;
  const avatar = configured.avatar || fallback.avatar;
  return {
    id,
    name: configured.display_name || fallback.display_name || id,
    avatar: avatar.startsWith("./") || avatar.startsWith("http")
      ? avatar
      : `./assets/${avatar}`,
  };
}

function conversationList() {
  const configured = state.characters || {};
  const ids = Object.keys(configured);
  const ordered = [
    ...["plana", "arona"].filter((id) => ids.includes(id)),
    ...ids.filter((id) => !["plana", "arona"].includes(id)),
  ];
  const list = ordered.map((id) => ({
    id: configured[id].conversation || `${id}_dm`,
    character: id,
    kind: "dm",
  }));
  if (list.length === 0) list.push({ id: "plana_dm", character: "plana", kind: "dm" });
  // 有第二个角色才有群聊（单角色部署保持和以前一样：只有普拉娜私信）
  if (ordered.length > 1) list.push({ id: GROUP_CONVERSATION, character: "", kind: "group" });
  return list;
}

function conversationInfo(conversationId) {
  return conversationList().find((item) => item.id === conversationId) || conversationList()[0];
}

function conversationTitle(conversation) {
  if (!conversation) return "私人对话";
  if (conversation.kind === "group") return "三人群聊";
  return characterInfo(conversation.character).name;
}

function conversationSubtitle(conversation) {
  if (!conversation) return "端到端私密空间";
  if (conversation.kind === "group") {
    const names = conversationList()
      .filter((item) => item.kind === "dm")
      .map((item) => characterInfo(item.character).name);
    return `老师 + ${names.join(" + ")}`;
  }
  if (conversation.character === "plana") return "端到端私密空间 · 与 AR 共用同一段记忆";
  return "业务支持 · 生活在电脑里";
}

function chatForConversation(conversationId) {
  return (state.chat || []).filter(
    (message) => (message.conversation || "plana_dm") === conversationId,
  );
}

function lastMessageOf(conversationId) {
  return [...chatForConversation(conversationId)].reverse()[0];
}

function seenKey(conversationId) {
  return `plana-seen-${conversationId}`;
}

function unreadCount(conversationId) {
  const seen = Number(localStorage.getItem(seenKey(conversationId)) || 0);
  return chatForConversation(conversationId).filter(
    (message) => message.role !== "user" && (message.ts || 0) > seen,
  ).length;
}

function markConversationSeen(conversationId) {
  const chat = chatForConversation(conversationId);
  const last = chat.length ? chat[chat.length - 1].ts || Date.now() / 1000 : Date.now() / 1000;
  try {
    localStorage.setItem(seenKey(conversationId), String(last));
  } catch (error) {
    /* localStorage 不可用时忽略未读 */
  }
}

function setActiveConversation(conversationId) {
  activeConversation = conversationId;
  try {
    localStorage.setItem("plana-active-conversation", conversationId);
  } catch (error) {
    /* ignore */
  }
  markConversationSeen(conversationId);
}

// 聊天区时间分隔：今天只有时间，昨天加“昨天”，更早加“X月X日”
function chatTimeLabel(ts) {
  const date = new Date(ts * 1000);
  const hours = date.getHours();
  const h12 = hours % 12 || 12;
  const time = `${String(h12).padStart(2, "0")}:${String(date.getMinutes()).padStart(2, "0")} ${hours < 12 ? "AM" : "PM"}`;
  const dayStart = (value) =>
    new Date(value.getFullYear(), value.getMonth(), value.getDate()).getTime();
  const days = Math.round((dayStart(new Date()) - dayStart(date)) / 86400000);
  if (days <= 0) return time;
  if (days === 1) return `昨天 ${time}`;
  return `${date.getMonth() + 1}月${date.getDate()}日 ${time}`;
}

// 只比较"界面上真的会变"的字段：state.ts / tokens.updated 每次落盘都变，
// 拿整份 JSON 比较会导致每秒重画（滚动位置被重置）。签名相同就不重画。
function signature(current) {
  const tasks = (current.tasks || []).map((task) => [
    task.id,
    task.state,
    task.updated,
    (task.steps || []).length,
  ]);
  const approvals = (current.approvals || []).map((item) => item.id);
  const tokens = current.tokens || {};
  const pick = (entry) => [entry?.today, entry?.total, entry?.session];
  const inbox = current.inbox || {};
  const tokenCharacters = Object.entries(tokens.characters || {}).map(
    ([key, value]) => [key, value?.today, value?.total],
  );
  return JSON.stringify({
    presence: [
      current.presence?.mode,
      current.presence?.phone,
      current.presence?.godot,
      current.presence?.desktop,
      current.presence?.mood,
    ],
    brain: [
      current.brain?.round,
      current.brain?.trigger,
      current.brain?.stage,
      current.brain?.status,
    ],
    brains: Object.entries(current.brains || {}).map(([key, value]) => [
      key,
      value?.round,
      value?.status,
      value?.stage,
    ]),
    digital: [
      current.digital?.status,
      current.digital?.current?.id,
      current.digital?.current?.state,
      current.digital?.current_step,
      current.digital?.current_tool,
      current.digital?.queued,
      current.digital?.today?.done,
      current.digital?.today?.failed,
    ],
    tasks,
    approvals,
    tokens: [pick(tokens.ollama), pick(tokens.harness)],
    tokenCharacters,
    inbox: [
      inbox.address,
      inbox.unread,
      (inbox.last || []).length,
      Object.entries(inbox.characters || {}).map(([key, value]) => [
        key,
        value?.address,
        value?.configured,
        value?.waiting_code,
      ]),
    ],
    services: Object.entries(current.services || {}).map(([key, item]) => [
      key,
      item?.online,
    ]),
    workspace: current.workspace,
    chat: (current.chat || []).map((item) => [
      item.conversation || "plana_dm",
      item.ts,
    ]),
    characters: Object.keys(current.characters || {}),
    superMode: !!current.settings?.super_mode,
  });
}

// ---------------------------------------------------------------- 聊天 ----

function renderConversations() {
  const list = $("#conversation-list");
  const conversations = conversationList();
  // 角色列表要等 /api/state 回来才有；在那之前别把 URL 里指定的会话重置掉
  if (
    Object.keys(state.characters || {}).length &&
    !conversations.some((item) => item.id === activeConversation)
  ) {
    setActiveConversation(conversations[0].id);
  }
  list.innerHTML = conversations
    .map((conversation) => {
      const isGroup = conversation.kind === "group";
      const info = isGroup
        ? { name: "三人群聊", avatar: "" }
        : characterInfo(conversation.character);
      const last = lastMessageOf(conversation.id);
      const preview = last
        ? last.text.replace(/\s+/g, " ").slice(0, 40)
        : "……在。";
      const unread = unreadCount(conversation.id);
      const groupPartners = conversationList()
        .filter((item) => item.kind === "dm")
        .map((item) => item.character);
      const avatar = isGroup
        ? `<span class="avatar-stack" aria-hidden="true"><img src="${characterInfo(groupPartners[0] || "plana").avatar}" alt=""><img src="${characterInfo(groupPartners[1] || groupPartners[0] || "arona").avatar}" alt=""></span>`
        : `<img class="avatar" src="${info.avatar}" alt="">`;
      return `<button class="conversation ${conversation.id === activeConversation ? "active" : ""}" data-conversation="${conversation.id}" title="${last ? escapeHtml(last.text.slice(0, 200)) : ""}">
    ${avatar}
    <span class="conversation-copy"><strong>${escapeHtml(info.name)}</strong><span>${escapeHtml(preview)}</span></span>
    ${
      unread
        ? `<span class="conversation-count">${unread > 99 ? "99+" : unread}</span>`
        : `<span class="conversation-time">${last ? clock(last.ts) : ""}</span>`
    }</button>`;
    })
    .join("");
  $$(".conversation", list).forEach((button) =>
    button.addEventListener("click", () => {
      setActiveConversation(button.dataset.conversation);
      activeView = "chat";
      render();
    }),
  );
}

function bubble(message, { showAvatar = true, showName = true, characterId } = {}) {
  const isUser = message.role === "user";
  const info = characterInfo(characterId || message.character);
  const article = document.createElement("article");
  article.className = `message ${isUser ? "user" : "assistant"}`;
  article.dataset.character = isUser ? "teacher" : info.id;
  if (!isUser) {
    if (showAvatar) {
      const avatar = document.createElement("img");
      avatar.className = "message-avatar";
      avatar.src = info.avatar;
      avatar.alt = info.name;
      article.append(avatar);
    }
    if (showName) {
      const author = document.createElement("span");
      author.className = "message-author";
      author.textContent = info.name;
      article.append(author);
    }
  }
  const text = document.createElement("div");
  text.className = "bubble";
  text.textContent = message.text;
  article.append(text);
  return article;
}

function superModeOn() {
  return !!state.settings?.super_mode;
}

function superWarningSeen() {
  try {
    return localStorage.getItem(SUPER_WARN_KEY) === "1";
  } catch (error) {
    return false;
  }
}

function markSuperWarningSeen() {
  try {
    localStorage.setItem(SUPER_WARN_KEY, "1");
  } catch (error) {
    /* localStorage 不可用时退化为每次提醒 */
  }
}

async function enableSuperMode() {
  try {
    await sendCommand({ type: "super_mode", enabled: true });
    toast("超级模式已开启");
    setTimeout(poll, 300);
  } catch (error) {
    toast("开启失败：PlanaServer 没在运行？");
  }
}

function showSuperWarning() {
  const overlay = document.createElement("div");
  overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal-card" role="dialog" aria-modal="true">
    <h3>⚠ 开启超级模式？</h3>
    <p>开启后，普拉娜的<b>数字身体</b>会以完全权限运行：</p>
    <ul>
      <li>可以读取<b>任意目录、任意文件</b>（包括工作区之外，例如 C:\\Users\\…）</li>
      <li>可以修改、覆盖、删除任意文件</li>
      <li>系统命令与外部操作<b>不再经过权限中心审批</b></li>
    </ul>
    <p class="modal-warn">只在你信任当前任务时临时开启；用完后请记得关掉。关闭后立刻恢复普通权限。<br>这个警告只在当前对话第一次开启时出现。</p>
    <div class="modal-actions">
      <button class="mini-button" data-cancel>取消</button>
      <button class="mini-button danger" data-confirm>我已了解，开启</button>
    </div></div>`;
  document.body.append(overlay);
  overlay.addEventListener("click", (event) => {
    if (event.target === overlay) overlay.remove();
  });
  $("[data-cancel]", overlay).addEventListener("click", () => overlay.remove());
  $("[data-confirm]", overlay).addEventListener("click", () => {
    overlay.remove();
    markSuperWarningSeen();
    enableSuperMode();
  });
}

async function toggleSuperMode() {
  if (superModeOn()) {
    try {
      await sendCommand({ type: "super_mode", enabled: false });
      toast("已关闭超级模式");
      setTimeout(poll, 300);
    } catch (error) {
      toast("关闭失败");
    }
    return;
  }
  // 每个对话只在第一次开启时弹警告
  if (!superWarningSeen()) {
    showSuperWarning();
    return;
  }
  enableSuperMode();
}

function updateChatHeader() {
  const button = $("#super-toggle");
  if (button) button.classList.toggle("on", superModeOn());
}

function thinkingNames(conversationId) {
  const conversation = conversationInfo(conversationId);
  const brains = state.brains || {};
  const ids =
    conversation.kind === "group"
      ? conversationList()
          .filter((item) => item.kind === "dm")
          .map((item) => item.character)
      : [conversation.character];
  return ids
    .filter((id) => brains[id]?.status === "running")
    .map((id) => characterInfo(id).name);
}

function chatShellKey() {
  return `${activeConversation}|${JSON.stringify(state.characters || {})}`;
}

function renderChat() {
  const conversation = conversationInfo(activeConversation);
  lastChatShell = chatShellKey();
  const title = conversationTitle(conversation);
  const info =
    conversation.kind === "group"
      ? { avatar: characterInfo("plana").avatar }
      : characterInfo(conversation.character);
  $("#topbar-label").textContent = title;
  $("#topbar-sub").textContent = conversationSubtitle(conversation);
  const root = $("#view-root");
  root.innerHTML = `<section class="chat-view">
    <div class="chat-heading"><div class="chat-title-pill"><img src="${info.avatar}" alt=""><strong>${escapeHtml(title)}</strong><span>⌄</span></div>
      <div class="chat-heading-actions"><button class="super-toggle ${superModeOn() ? "on" : ""}" id="super-toggle" title="超级模式：数字身体获得完全权限（点击开启 / 关闭）">⚡ 超级模式</button><button class="small-action" title="刷新" aria-label="刷新" id="chat-refresh"><svg viewBox="0 0 24 24"><path d="M20 12a8 8 0 1 1-2.3-5.6M20 4v5h-5"/></svg></button></div></div>
    <div class="messages" id="messages"><div class="date-divider">${conversation.kind === "group" ? `本地群聊 · ${escapeHtml(conversationSubtitle(conversation))}` : conversation.character === "plana" ? "本地会话 · 与 AR 共用同一段记忆" : "本地会话 · 生活在这台电脑里"}</div></div>
    <div class="composer-wrap"><form class="composer" id="message-form"><button class="composer-add" type="button" id="attach-button" aria-label="添加附件">+</button><textarea id="message-input" rows="1" placeholder="${conversation.kind === "group" ? "在群里说点什么" : `给${escapeHtml(title)}发消息`}" aria-label="消息内容"></textarea><div class="composer-right"><button class="composer-tool" type="button" id="emoji-button" aria-label="表情"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M8.5 14.5s1.2 2 3.5 2 3.5-2 3.5-2M9 9.5h.01M15 9.5h.01"/></svg></button><button class="send-button" type="submit" aria-label="发送消息"><svg viewBox="0 0 24 24"><path d="M5 12h14M13 6l6 6-6 6"/></svg></button></div></form></div>
  </section>`;
  lastChatCount = -1; // 重新进入聊天页时强制重画消息列表
  markConversationSeen(activeConversation);
  renderChatMessages();
  $("#message-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const input = $("#message-input");
    const value = input.value.trim();
    if (!value) return;
    input.value = "";
    input.style.height = "auto";
    syncChatSpace();
    try {
      await sendCommand({
        type: "chat",
        text: value,
        conversation: activeConversation,
      });
      toast("消息已送达");
      setTimeout(poll, 400);
    } catch (error) {
      toast("发送失败：PlanaServer 没在运行？");
    }
  });
  $("#message-input").addEventListener("input", (event) => {
    event.target.style.height = "auto";
    event.target.style.height = `${Math.min(event.target.scrollHeight, 100)}px`;
    syncChatSpace();
  });
  $("#message-input").addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      $("#message-form").requestSubmit();
    }
  });
  $("#chat-refresh").addEventListener("click", poll);
  $("#super-toggle").addEventListener("click", toggleSuperMode);
  $("#attach-button").addEventListener("click", () => toast("附件入口已预留"));
  $("#emoji-button").addEventListener("click", () => toast("表情选择器已预留"));
  $("#message-input").focus();
  syncChatSpace();
}

// 输入框长高时，消息区底部留白跟着变，最后一条始终停在输入框上方
function syncChatSpace() {
  const view = $(".chat-view");
  const wrap = view ? $(".composer-wrap", view) : null;
  const box = $("#messages");
  if (!view || !wrap || !box) return;
  const pinned = box.scrollTop + box.clientHeight >= box.scrollHeight - 8;
  view.style.setProperty(
    "--composer-space",
    `${Math.max(wrap.offsetHeight + 56, 140)}px`,
  );
  if (pinned) box.scrollTop = box.scrollHeight;
}

function renderChatMessages() {
  const box = $("#messages");
  if (!box) return;
  const chat = chatForConversation(activeConversation);
  const thinking = thinkingNames(activeConversation);
  // 消息条数/正在思考的人/会话三者都没变才跳过（否则"正在想……"不出现）
  const renderKey = `${activeConversation}|${chat.length}|${thinking.join(",")}`;
  if (renderKey === lastChatCount) return;
  lastChatCount = renderKey;
  const pinned = box.scrollTop + box.clientHeight >= box.scrollHeight - 40;
  // 只清消息和时间分隔；顶部那条“本地会话”静态分隔不能删
  $$("article.message, .date-divider.chat-time", box).forEach((node) =>
    node.remove(),
  );
  // 连续且同一角色的消息成一组：名称只在组内第一条、头像只挂在组内最后一条；
  // 与上一条相隔超过 4 分钟时，先插一条居中的时间分隔
  const speakerOf = (message) =>
    message.role === "user" ? "teacher" : message.character || "plana";
  chat.forEach((message, index) => {
    const prev = chat[index - 1];
    if (prev?.ts && message.ts && message.ts - prev.ts > 240) {
      const divider = document.createElement("div");
      divider.className = "date-divider chat-time";
      divider.textContent = chatTimeLabel(message.ts);
      box.append(divider);
    }
    if (message.role === "user") {
      box.append(bubble(message));
      return;
    }
    const sameAsPrev = prev && speakerOf(prev) === speakerOf(message);
    const next = chat[index + 1];
    const sameAsNext = next && speakerOf(next) === speakerOf(message);
    box.append(
      bubble(message, {
        showName: !sameAsPrev,
        showAvatar: !sameAsNext,
        characterId: message.character || "plana",
      }),
    );
  });
  if (thinking.length) {
    const typing = document.createElement("div");
    typing.className = "typing-line";
    typing.innerHTML = `<i></i><i></i><i></i><span>${escapeHtml(thinking.join("、"))}正在想……</span>`;
    box.append(typing);
  }
  if (pinned) box.scrollTop = box.scrollHeight;
  markConversationSeen(activeConversation);
}

// ---------------------------------------------------------------- 模块 ----

const pageInfo = {
  presence: ["状态总览", "每个角色此刻的状态、连接与运行情况。"],
  tasks: ["任务队列", "数字身体正在做什么、排队什么、卡在哪一步。"],
  workspace: ["工作区", "主仓库与独立工作副本（她改代码不会碰到主仓库）。"],
  inbox: ["收件箱", "邮箱通道收到的信件与任务入口。"],
  memory: ["记忆", "每个角色一套长期记忆（memory/{角色}/memory.md）。"],
  permissions: ["权限中心", "需要你批准的系统级操作与受保护文件改动。"],
  activity: ["活动记录", "真实工具调用与运行事件，按时间倒序。"],
};

function moduleHeader(view, action = "") {
  const [title, subtitle] = pageInfo[view];
  return `<div class="module-title-row"><div><div class="module-eyebrow">PLANA · ${view.toUpperCase()}</div><h1 class="module-title">${title}</h1><p class="module-subtitle">${subtitle}</p></div>${action ? `<button class="module-action" data-action="${action}">＋　${action}</button>` : ""}</div>`;
}

function cardTitle(title, note = "") {
  return `<div class="card-title-row"><h2 class="card-title">${title}</h2>${note ? `<span class="card-note">${note}</span>` : ""}</div>`;
}

function escapeHtml(text) {
  return String(text ?? "").replace(
    /[&<>"']/g,
    (ch) =>
      ({
        "&": "&amp;",
        "<": "&lt;",
        ">": "&gt;",
        '"': "&quot;",
        "'": "&#39;",
      })[ch],
  );
}

function statePill(value) {
  const map = {
    queued: ["已排队", ""],
    running: ["进行中", "green"],
    waiting_approval: ["待批准", "amber"],
    done: ["完成", "green"],
    failed: ["失败", "amber"],
    cancelled: ["已取消", "gray"],
    rejected: ["已拒绝", "gray"],
  };
  const [label, klass] = map[value] || [value || "未知", "gray"];
  return `<span class="pill ${klass}">${label}</span>`;
}

function tokenCard() {
  const tokens = state.tokens || {};
  const perCharacter = tokens.characters || {};
  const ids = Object.keys(perCharacter).length
    ? Object.keys(perCharacter)
    : ["plana"];
  const block = (id) => {
    const info = characterInfo(id);
    // 旧版 state.json 没有 characters 分账：用顶层 ollama/harness 兜底
    const legacy = {
      ollama: tokens.ollama || {},
      harness: tokens.harness || {},
      today:
        Number(tokens.ollama?.today || 0) + Number(tokens.harness?.today || 0),
    };
    const entry = perCharacter[id] || legacy;
    const ollama = entry.ollama || {};
    const harness = entry.harness || {};
    const total = Number(ollama.total || 0) + Number(harness.total || 0);
    const session = Number(ollama.session || 0) + Number(harness.session || 0);
    return `<div class="token-block">
      <h3>${escapeHtml(info.name)}</h3>
      <div class="hint">对话 ${fmt(ollama.today)} · 数字身体 ${fmt(harness.today)}</div>
      <div class="token-values"><strong>${fmt(entry.today)}</strong><span>今日</span>
        <strong>${fmt(total)}</strong><span>累计</span>
        <strong>${fmt(session)}</strong><span>本进程</span></div></div>`;
  };
  return `<article class="card wide">${cardTitle("Token 使用", "按角色分池 · 今日 / 累计 / 本进程")}
    <div class="token-grid">${ids.map(block).join("")}</div></article>`;
}

function taskSteps(task) {
  const steps = (task.steps || []).slice(-4);
  if (!steps.length) return "";
  return `<div class="step-list">${steps
    .map((step) => {
      const kind =
        step.type === "tool"
          ? "tool"
          : step.type === "error"
            ? "error"
            : step.type === "tool_result"
              ? "ok"
              : "";
      const label =
        step.type === "tool"
          ? `调用 ${escapeHtml(step.tool || "")}`
          : escapeHtml(step.summary || "");
      return `<div class="step-row ${kind}"><span class="step-dot"></span><span class="step-text">${label}</span></div>`;
    })
    .join("")}</div>`;
}

const KIND_LABELS = {
  observe: "只读观察",
  code: "修改代码",
  system: "系统操作",
};

function taskRow(task) {
  const icon = task.kind === "code" ? "⌘" : task.kind === "system" ? "◇" : "◌";
  const kind = KIND_LABELS[task.kind] || task.kind || "";
  const source = task.source?.kind || "user";
  const owner = characterInfo(task.character || "plana").name;
  const meta = `${owner} · ${kind} · ${source}${task.branch ? ` · ${task.branch}` : ""}`;
  return `<div class="task-row"><span class="task-icon">${icon}</span>
    <div class="task-copy"><strong title="${escapeHtml(task.title || "")}">${escapeHtml(task.title || "")}</strong>
      <span class="task-sub">${escapeHtml(meta)}</span>
      ${taskSteps(task)}</div>${statePill(task.state)}</div>`;
}

// 本地 api 端（PlanaDesktop 探测 config.json 里的端口后写进 state.services）
const SERVICE_LABELS = {
  asr: ["🎙", "ASR 语音转文字"],
  hand: ["✋", "手部检测"],
  yolo: ["👁", "YOLO 识别"],
  relay: ["◉", "主服务端"],
  ardy: ["🏃", "ARDY 动作生成"],
  tts: ["🎵", "GPT-SoVITS"],
};

function serviceRow(key) {
  const [icon, label] = SERVICE_LABELS[key];
  const info = (state.services || {})[key] || {};
  const endpoint = info.host ? `${info.host}:${info.port}` : "端口未知";
  return `<div class="task-row"><span class="task-icon">${icon}</span><span class="task-copy"><strong>${label}</strong><span>${endpoint}</span></span><span class="pill ${info.online ? "green" : "gray"}">${info.online ? "在线" : "离线"}</span></div>`;
}

function renderModule(view) {
  // 保留滚动位置：状态刷新时用户正在往下看，不能把人弹回顶部
  const previous = $(".module-view");
  const scrollTop = previous ? previous.scrollTop : 0;
  $("#topbar-label").textContent = pageInfo[view][0];
  $("#topbar-sub").textContent = "Plana Desktop";
  const wrap = $("#view-root");
  wrap.innerHTML =
    '<section class="module-view"><div class="module-wrap" id="module-wrap"></div></section>';
  const root = $("#module-wrap");
  const presence = state.presence || {};
  const brain = state.brain || {};
  const digital = state.digital || {};
  const workspace = state.workspace || {};
  const inbox = state.inbox || {};
  const tasks = state.tasks || [];

  if (view === "presence") {
    const modeLabel =
      { ar: "AR 在线", desktop: "桌面在线", away: "无人可见" }[presence.mode] ||
      "未知";
    const digitalLabel =
      digital.status === "ready"
        ? "● 数字身体就绪"
        : digital.status === "unavailable"
          ? "● 数字身体未就绪"
          : "● 数字身体启动中";
    const roleRows = conversationList()
      .filter((item) => item.kind === "dm")
      .map((item) => {
        const brainState = (state.brains || {})[item.character] || {};
        const info = characterInfo(item.character);
        const statusLabel =
          brainState.status === "running"
            ? "思考中"
            : brainState.status === "sleep"
              ? "休眠"
              : brainState.status === "away"
                ? "无人可见"
                : "待机";
        const klass =
          brainState.status === "running"
            ? "green"
            : brainState.status === "away"
              ? "gray"
              : "";
        return `<div class="task-row"><img class="avatar" src="${info.avatar}" alt=""><span class="task-copy"><strong>${escapeHtml(info.name)}</strong><span>${escapeHtml(brainState.stage || brainState.wait || "等待新的安排")}</span></span><span class="pill ${klass}">${statusLabel}</span></div>`;
      })
      .join("");
    root.innerHTML = `${moduleHeader(view)}
      <div class="status-hero"><img src="${characterInfo("plana").avatar}" alt="普拉娜">
        <div><h2>我在这里，老师。</h2><p>${modeLabel} · ${escapeHtml(presence.mood || brain.stage || "等待新的安排")}</p></div>
        <span class="status-chip">${digitalLabel}</span></div>
      <div class="card-grid">
        <article class="card">${cardTitle("运行状态")}
          <div class="metric-row">
            <div class="metric"><strong>第 ${brain.round || 0} 轮</strong><span>大脑轮次</span></div>
            <div class="metric"><strong>${escapeHtml(brain.stage || "休眠")}</strong><span>当前阶段</span></div>
            <div class="metric"><strong>${escapeHtml(brain.trigger || "—")}</strong><span>本轮触发</span></div>
          </div>
          ${roleRows}
          <div class="task-row"><span class="task-copy"><strong>权限模式</strong><span>${superModeOn() ? "超级模式：任意路径可读写，无需审批" : "普通模式：只读工作区，代码任务写独立副本"}</span></span><span class="pill ${superModeOn() ? "amber" : "green"}">${superModeOn() ? "超级" : "普通"}</span></div></article>
        <article class="card">${cardTitle("数字身体", digital.status || "")}
          <div class="task-row"><span class="task-icon">⌘</span><span class="task-copy">
            <strong>${escapeHtml(digital.current?.title || "暂无进行中的任务")}</strong>
            <span>${escapeHtml(digital.current_step || digital.reason || (digital.version ? `dsh ${digital.version}` : "等待任务"))}</span></span>
            ${statePill(digital.current?.state || (digital.status === "ready" ? "done" : "failed"))}</div>
          <div class="metric-row" style="margin-top:10px">
            <div class="metric"><strong>${digital.queued || 0}</strong><span>排队</span></div>
            <div class="metric"><strong>${digital.today?.done || 0}</strong><span>今日完成</span></div>
            <div class="metric"><strong>${digital.today?.failed || 0}</strong><span>今日失败</span></div>
          </div></article>
        ${tokenCard()}
        <article class="card wide">${cardTitle("连接概况")}
          <div class="connection-grid">
            <div class="task-row"><span class="task-icon">📱</span><span class="task-copy"><strong>iPhone / AR</strong><span>${presence.phone ? "已接入流与语音" : "未接入"}</span></span><span class="pill ${presence.phone ? "green" : "gray"}">${presence.phone ? "在线" : "离线"}</span></div>
            <div class="task-row"><span class="task-icon">◇</span><span class="task-copy"><strong>Godot 渲染端</strong><span>${presence.godot ? "控制通道已连接" : "等待 Godot 接入"}</span></span><span class="pill ${presence.godot ? "green" : "gray"}">${presence.godot ? "在线" : "离线"}</span></div>
            <div class="task-row"><span class="task-icon">⌂</span><span class="task-copy"><strong>PlanaDesktop</strong><span>${presence.desktop ? "本窗口（状态实时）" : "心跳过期"}</span></span><span class="pill ${presence.desktop ? "green" : "gray"}">${presence.desktop ? "在线" : "离线"}</span></div>
            <div class="task-row"><span class="task-icon">✉</span><span class="task-copy"><strong>邮箱通道</strong><span>${inbox.address || "未配置"}</span></span><span class="pill ${inbox.address ? "green" : "gray"}">${inbox.address ? "已连接" : "未配置"}</span></div>
            ${Object.keys(SERVICE_LABELS).map(serviceRow).join("")}
          </div></article>
        <article class="card wide">${cardTitle("最近任务", `${tasks.length} 项`)}
          ${tasks.length ? tasks.slice(0, 3).map(taskRow).join("") : '<div class="empty-state">还没有任务。对她说一句「帮我看看最近的提交」，她会交给数字身体。</div>'}</article>
      </div>`;
  }

  if (view === "tasks") {
    const running = tasks.filter((task) =>
      ["running", "queued", "waiting_approval"].includes(task.state),
    );
    const finished = tasks.filter(
      (task) => !["running", "queued", "waiting_approval"].includes(task.state),
    );
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle("进行中 / 排队", `${running.length} 项`)}
          ${running.length ? running.map(taskRow).join("") : '<div class="empty-state">队列是空的。她空闲时也可以自己找只读任务做（每天有上限）。</div>'}</article>
        <article class="card wide">${cardTitle("最近完成", `${finished.length} 项`)}
          ${finished.length ? finished.map(taskRow).join("") : '<div class="empty-state">还没有完成的任务。</div>'}</article>
      </div>`;
  }

  if (view === "workspace") {
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle("主仓库", workspace.ready ? "工作副本已隔离" : "工作区未就绪")}
          <div class="repo-row"><span class="task-icon">⌘</span><span class="repo-copy"><strong>${escapeHtml(workspace.repo || "")}</strong><span>${escapeHtml(workspace.workspace || "")}</span></span><span class="repo-branch">◉ ${escapeHtml(workspace.branch || "—")}</span></div>
          <div class="repo-row"><span class="task-icon">◈</span><span class="repo-copy"><strong>数字身体工作副本</strong><span>${escapeHtml(workspace.worktree || "未创建")}（改动只留在这里）</span></span><span class="pill ${workspace.ready ? "green" : "amber"}">${workspace.ready ? "就绪" : "未就绪"}</span></div></article>
        <article class="card">${cardTitle("工程状态")}
          <div class="metric-row">
            <div class="metric"><strong>${workspace.dirty || 0}</strong><span>主仓库改动</span></div>
            <div class="metric"><strong>${digital.today?.done || 0}</strong><span>今日任务</span></div>
            <div class="metric"><strong>${digital.today?.failed || 0}</strong><span>今日失败</span></div>
          </div></article>
        <article class="card">${cardTitle("说明")}
          <div class="task-row"><span class="task-copy"><strong>改代码不会直接生效</strong><span>她在 git worktree 里提交任务分支，由你审查后再合并。</span></span></div>
          <div class="task-row"><span class="task-copy"><strong>patch 存档</strong><span>PlanaServer/state/patches/&lt;任务 id&gt;.patch</span></span></div></article>
      </div>`;
  }

  if (view === "inbox") {
    const mails = inbox.last || [];
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle("最近邮件", `${inbox.unread || 0} 封未读`)}
          ${
            mails.length
              ? [...mails]
                  .reverse()
                  .map(
                    (
                      mail,
                    ) => `<div class="inbox-row"><img class="avatar" src="${planaAvatar}" alt="">
            <span class="inbox-copy"><strong>${escapeHtml(mail.from || "")}</strong><span>${escapeHtml(mail.subject || "")}</span></span>
            <span class="card-note">${escapeHtml(mail.time || "")}</span>
            ${mail.task ? '<span class="pill amber">任务</span>' : ""}</div>`,
                  )
                  .join("")
              : '<div class="empty-state">还没有收到邮件。任务类邮件需要在主题或正文带上 #plana-token。</div>'
          }</article>
        <article class="card wide">${cardTitle("通道状态")}
          ${
            Object.entries(inbox.characters || {})
              .map(([id, value]) => {
                const info = characterInfo(id);
                const stateLabel = value.configured
                  ? "监听中"
                  : value.waiting_code
                    ? "等授权码"
                    : "未配置";
                const klass = value.configured
                  ? "green"
                  : value.waiting_code
                    ? "amber"
                    : "gray";
                return `<div class="task-row"><span class="task-icon">✉</span><span class="task-copy"><strong>${escapeHtml(value.address || info.name + " 的邮箱")}</strong><span>${info.name} · IMAP 轮询 + SMTP 线程化回信</span></span><span class="pill ${klass}">${stateLabel}</span></div>`;
              })
              .join("") ||
            `<div class="task-row"><span class="task-icon">✉</span><span class="task-copy"><strong>${escapeHtml(inbox.address || "未配置邮箱")}</strong><span>IMAP 轮询 + SMTP 线程化回信</span></span><span class="pill ${inbox.address ? "green" : "gray"}">${inbox.address ? "监听中" : "未配置"}</span></div>`
          }
          <div class="task-row"><span class="task-icon">⌘</span><span class="task-copy"><strong>桌面聊天</strong><span>三个会话共用各自的记忆；私信互不可见</span></span><span class="pill green">已连接</span></div></article>
      </div>`;
  }

  if (view === "memory") {
    const tabs = conversationList()
      .filter((item) => item.kind === "dm")
      .map(
        (item) =>
          `<button class="memory-tab ${memoryCharacter === item.character ? "active" : ""}" data-memory-character="${item.character}">${escapeHtml(characterInfo(item.character).name)}</button>`,
      )
      .join("");
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle(`${escapeHtml(characterInfo(memoryCharacter).name)}的长期记忆`, `共 ${memory.length} 条`)}
          <div class="memory-tabs">${tabs}</div>
          ${
            memory.length
              ? memory
                  .slice(-30)
                  .reverse()
                  .map(
                    (
                      item,
                    ) => `<div class="memory-row"><span class="task-icon">♡</span>
            <span class="memory-copy"><strong>${escapeHtml(item.content)}</strong><span>${escapeHtml(item.type)} · ${escapeHtml(item.created)} · 重要度 ${item.importance}</span></span>
            <span class="pill">${escapeHtml(item.type)}</span></div>`,
                  )
                  .join("")
              : '<div class="empty-state">还没有记忆。</div>'
          }</article>
      </div>`;
    $$("[data-memory-character]", root).forEach((button) =>
      button.addEventListener("click", () => {
        memoryCharacter = button.dataset.memoryCharacter;
        memory = [];
        loadMemory();
      }),
    );
  }

  if (view === "permissions") {
    const approvals = state.approvals || [];
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle("等待审查", `${approvals.length} 项`)}
          ${
            approvals.length
              ? approvals
                  .map(
                    (
                      item,
                    ) => `<div class="permission-row"><span class="permission-icon">◇</span>
            <span class="permission-copy"><strong>${escapeHtml(item.title)}</strong>
              <span>${escapeHtml(item.reason || "")} · ${escapeHtml(item.kind || "")} · 风险 ${escapeHtml(item.risk || "")}</span>
              <div class="approval-actions"><button class="mini-button approve" data-approve="${item.id}">允许执行</button><button class="mini-button" data-reject="${item.id}">拒绝</button></div></span>
            <span class="pill amber">待确认</span></div>`,
                  )
                  .join("")
              : '<div class="empty-state">没有待批准的操作。系统级任务会先出现在这里。</div>'
          }</article>
        <article class="card">${cardTitle("操作范围")}
          <div class="task-row"><span class="task-copy"><strong>只读观察</strong><span>自动执行，不打扰你</span></span><span class="pill green">允许</span></div>
          <div class="task-row"><span class="task-copy"><strong>修改代码</strong><span>只在独立工作副本，合并前需你审查</span></span><span class="pill">审查</span></div>
          <div class="task-row"><span class="task-copy"><strong>系统操作</strong><span>执行前必须在这里批准</span></span><span class="pill amber">需确认</span></div></article>
        <article class="card">${cardTitle("权限模式", superModeOn() ? "已开启" : "普通")}
          <div class="task-row"><span class="task-copy"><strong>${superModeOn() ? "超级模式" : "普通模式"}</strong><span>${superModeOn() ? "数字身体可访问任意路径、修改任意文件、无需审批" : "数字身体只能读工作区；代码任务写独立副本；系统操作需批准"}</span></span>
            <button class="mini-button ${superModeOn() ? "" : "danger"}" id="perm-super-toggle">${superModeOn() ? "关闭" : "开启"}</button></div>
          <div class="task-row"><span class="task-copy"><strong>为什么没有待批准？</strong><span>普通模式下越界访问会被沙盒直接拒绝，本就不产生审批；这类失败任务现在会生成“权限不足 → 完全权限重试”的审批项。</span></span></div></article>
      </div>`;
    $$("[data-approve]", root).forEach((button) =>
      button.addEventListener("click", async () => {
        await sendCommand({ type: "approve", id: button.dataset.approve });
        toast("已批准");
        setTimeout(poll, 300);
      }),
    );
    $$("[data-reject]", root).forEach((button) =>
      button.addEventListener("click", async () => {
        await sendCommand({ type: "reject", id: button.dataset.reject });
        toast("已拒绝");
        setTimeout(poll, 300);
      }),
    );
    $("#perm-super-toggle")?.addEventListener("click", toggleSuperMode);
  }

  if (view === "activity") {
    const rows = [...journal].reverse();
    root.innerHTML = `${moduleHeader(view)}
      <div class="card-grid">
        <article class="card wide">${cardTitle("活动记录", `${rows.length} 条`)}
          <div class="activity-list">${
            rows.length
              ? rows
                  .map(
                    (
                      entry,
                    ) => `<div class="log-row"><span class="log-time">${escapeHtml(entry.time || "")}</span>
            <span class="log-copy"><strong>${escapeHtml(entry.title || "")}</strong><span>${escapeHtml(entry.detail || "")}</span></span>
            <span class="pill ${entry.status === "error" ? "amber" : entry.status === "warn" ? "amber" : entry.status === "pending" ? "amber" : "green"}">${escapeHtml(entry.status || "ok")}</span></div>`,
                  )
                  .join("")
              : '<div class="empty-state">还没有活动记录。她做的每件事都会真实地记在这里。</div>'
          }</div></article>
      </div>`;
  }

  // 内容换完后把滚动位置放回去（内容变高/变矮时浏览器会自然夹紧）
  const scroller = $(".module-view");
  if (scroller) scroller.scrollTop = scrollTop;
}

// ---------------------------------------------------------------- 主渲染 ----

function updateChrome() {
  const digital = state.digital || {};
  const button = $("#activity-shortcut");
  if (button) {
    const ready = digital.status === "ready";
    button.innerHTML = `<span class="pulse-dot"></span>${ready ? "数字身体就绪" : "数字身体未就绪"}`;
  }
  const counts = {
    tasks: (state.tasks || []).filter((t) =>
      ["running", "queued", "waiting_approval"].includes(t.state),
    ).length,
    inbox: (state.inbox || {}).unread || 0,
    permissions: (state.approvals || []).length,
  };
  $$("[data-view]").forEach((item) => {
    const badge = $(".nav-count", item);
    if (!badge) return;
    const key = item.dataset.view;
    if (key in counts) {
      badge.textContent = String(counts[key]);
      badge.hidden = counts[key] === 0;
    }
  });
  $$("[data-view]").forEach((item) =>
    item.classList.toggle("active", item.dataset.view === activeView),
  );
}

function render() {
  document
    .querySelector(".main-panel")
    ?.classList.toggle("chat-mode", activeView === "chat");
  updateChrome();
  renderConversations();
  if (activeView === "chat") renderChat();
  else renderModule(activeView);
}

// ---------------------------------------------------------------- 轮询 ----

async function poll() {
  try {
    const next = await api("/api/state");
    const snap = signature(next);
    if (snap !== lastSignature) {
      state = next;
      lastSignature = snap;
      updateChrome();
      renderConversations();
      if (activeView === "chat") {
        if (chatShellKey() !== lastChatShell) {
          renderChat();   // 角色/会话元数据变了：重建标题、占位符、消息区
        } else {
          updateChatHeader();
          renderChatMessages();
        }
      } else {
        render();
      }
    }
    const query = lastJournalId
      ? `?after=${encodeURIComponent(lastJournalId)}`
      : "?limit=80";
    const fresh = await api(`/api/journal${query}`);
    if (fresh.items?.length) {
      journal = journal.concat(fresh.items).slice(-200);
      lastJournalId = journal[journal.length - 1].id;
      if (activeView === "activity") renderModule("activity");
    }
    if (activeView === "memory" && !memory.length) {
      await loadMemory();
    }
  } catch (error) {
    const button = $("#activity-shortcut");
    if (button)
      button.innerHTML = '<span class="pulse-dot"></span>PlanaServer 未连接';
  }
}

async function loadMemory() {
  try {
    memory =
      (
        await api(
          `/api/memory?character=${encodeURIComponent(memoryCharacter)}`,
        )
      ).items || [];
  } catch (error) {
    memory = [];
  }
  if (activeView === "memory") renderModule("memory");
}

$$(".nav-item").forEach((button) =>
  button.addEventListener("click", () => {
    activeView = button.dataset.view;
    if (activeView === "memory") memory = [];
    render();
    if (activeView === "memory") loadMemory();
  }),
);
$("#new-chat").addEventListener("click", () => {
  activeView = "chat";
  render();
});
$("#show-all").addEventListener("click", () => {
  activeView = "chat";
  render();
});
$("#activity-shortcut").addEventListener("click", () => {
  activeView = "activity";
  render();
});
$("#window-close").addEventListener("click", () =>
  windowAction("close_window"),
);
$("#window-minimize").addEventListener("click", () =>
  windowAction("minimize_window"),
);
$("#window-maximize").addEventListener("click", () =>
  windowAction("toggle_maximize"),
);

const windowDragHandle = $(".window-title");
let windowDragCandidate = null,
  windowDragOffset = null,
  windowDragLatest = null,
  windowMovePending = false;
let windowResizeCandidate = null,
  windowResizeSession = null,
  windowResizeLatest = null,
  windowResizePending = false;
function resizeEdgesAt(event) {
  const edge = 12,
    width = document.documentElement.clientWidth,
    height = document.documentElement.clientHeight;
  const edges = [];
  if (event.clientX < edge) edges.push("left");
  else if (event.clientX >= width - edge) edges.push("right");
  if (event.clientY < edge) edges.push("top");
  else if (event.clientY >= height - edge) edges.push("bottom");
  return edges;
}
function flushWindowResize() {
  if (!windowResizeSession || !windowResizeLatest || windowResizePending)
    return;
  const size = windowResizeLatest;
  windowResizeLatest = null;
  windowResizePending = true;
  window.pywebview.api
    .resize_window(
      size.width,
      size.height,
      windowResizeSession.anchor_east,
      windowResizeSession.anchor_south,
    )
    .finally(() => {
      windowResizePending = false;
      if (windowResizeLatest) flushWindowResize();
    });
}
document.addEventListener("pointerdown", (event) => {
  if (event.button !== 0 || !window.pywebview?.api) return;
  const edges = resizeEdgesAt(event);
  if (!edges.length) return;
  event.preventDefault();
  event.target.setPointerCapture?.(event.pointerId);
  const candidate = {
    pointerId: event.pointerId,
    screenX: event.screenX,
    screenY: event.screenY,
    edges,
    started: false,
  };
  windowResizeCandidate = candidate;
  windowResizeSession = null;
  windowResizeLatest = null;
  window.pywebview.api
    .begin_window_resize(edges.join(","))
    .then((session) => {
      if (windowResizeCandidate !== candidate) return;
      if (session.maximized) {
        windowResizeCandidate = null;
        return;
      }
      windowResizeSession = {
        ...session,
        startX: candidate.screenX,
        startY: candidate.screenY,
        edges,
      };
      flushWindowResize();
    })
    .catch(() => {
      if (windowResizeCandidate === candidate) windowResizeCandidate = null;
    });
});
document.addEventListener("pointermove", (event) => {
  const candidate = windowResizeCandidate;
  if (!candidate) {
    // 悬停窗口边缘时的缩放光标指示（标题栏的 move 光标已按需求移除）
    const edges = resizeEdgesAt(event);
    const cursor =
      edges.includes("left") || edges.includes("right")
        ? edges.includes("top") || edges.includes("bottom")
          ? "nwse-resize"
          : "ew-resize"
        : edges.includes("top") || edges.includes("bottom")
          ? "ns-resize"
          : "";
    document.documentElement.style.cursor = cursor;
    return;
  }
  if (event.pointerId !== candidate.pointerId) return;
  if (
    Math.hypot(
      event.screenX - candidate.screenX,
      event.screenY - candidate.screenY,
    ) < 2
  )
    return;
  candidate.started = true;
  if (!windowResizeSession) return;
  const dx = event.screenX - windowResizeSession.startX,
    dy = event.screenY - windowResizeSession.startY;
  let width = windowResizeSession.width,
    height = windowResizeSession.height;
  if (windowResizeSession.edges.includes("left")) width -= dx;
  else if (windowResizeSession.edges.includes("right")) width += dx;
  if (windowResizeSession.edges.includes("top")) height -= dy;
  else if (windowResizeSession.edges.includes("bottom")) height += dy;
  windowResizeLatest = { width, height };
  flushWindowResize();
});
function finishWindowResize(event) {
  if (windowResizeCandidate?.pointerId !== event.pointerId) return;
  windowResizeCandidate = null;
  windowResizeSession = null;
  windowResizeLatest = null;
}
document.addEventListener("pointerup", finishWindowResize);
document.addEventListener("pointercancel", finishWindowResize);
function flushWindowMove() {
  if (!windowDragOffset || !windowDragLatest || windowMovePending) return;
  const point = windowDragLatest;
  windowDragLatest = null;
  windowMovePending = true;
  window.pywebview.api
    .move_window(
      point.x - windowDragOffset.offset_x,
      point.y - windowDragOffset.offset_y,
    )
    .finally(() => {
      windowMovePending = false;
      if (windowDragLatest) flushWindowMove();
    });
}
windowDragHandle.addEventListener("pointerdown", (event) => {
  if (event.button !== 0 || event.clientY < 12 || !window.pywebview?.api)
    return;
  event.preventDefault();
  windowDragHandle.setPointerCapture(event.pointerId);
  windowDragCandidate = {
    pointerId: event.pointerId,
    screenX: event.screenX,
    screenY: event.screenY,
    clientX: event.clientX,
    clientY: event.clientY,
    started: false,
  };
  windowDragOffset = null;
  windowDragLatest = null;
});
document.addEventListener("pointermove", (event) => {
  if (!windowDragCandidate || event.pointerId !== windowDragCandidate.pointerId)
    return;
  windowDragLatest = { x: event.screenX, y: event.screenY };
  if (!windowDragCandidate.started) {
    if (
      Math.hypot(
        event.screenX - windowDragCandidate.screenX,
        event.screenY - windowDragCandidate.screenY,
      ) < 4
    )
      return;
    windowDragCandidate.started = true;
    const candidate = windowDragCandidate;
    window.pywebview.api
      .begin_window_drag(
        candidate.screenX,
        candidate.screenY,
        candidate.clientX,
        candidate.clientY,
      )
      .then((offset) => {
        if (windowDragCandidate?.pointerId === candidate.pointerId) {
          windowDragOffset = offset;
          flushWindowMove();
        }
      })
      .catch(() => {
        windowDragCandidate = null;
      });
  } else flushWindowMove();
});
function finishWindowDrag(event) {
  if (windowDragCandidate?.pointerId !== event.pointerId) return;
  windowDragCandidate = null;
  windowDragOffset = null;
  windowDragLatest = null;
}
document.addEventListener("pointerup", finishWindowDrag);
document.addEventListener("pointercancel", finishWindowDrag);
windowDragHandle.addEventListener("dblclick", (event) => {
  event.preventDefault();
  windowAction("toggle_maximize");
});

function windowAction(action) {
  if (window.pywebview?.api?.[action]) window.pywebview.api[action]();
  else toast("请通过 start.bat 在 Windows 桌面窗口中运行");
}

// ---------------------------------------------------------------- 主题 ----

const themeTrigger = $("#theme-trigger");
const themeMenu = $("#theme-menu");
const themeChoices = $$("[data-theme-choice]", themeMenu);
const systemTheme = window.matchMedia("(prefers-color-scheme: dark)");
let themePreference = localStorage.getItem("plana-theme") || "system";
function applyTheme(preference = themePreference) {
  themePreference = preference;
  const dark =
    preference === "dark" || (preference === "system" && systemTheme.matches);
  document.documentElement.dataset.theme = dark ? "dark" : "light";
  themeChoices.forEach((choice) =>
    choice.setAttribute(
      "aria-checked",
      String(choice.dataset.themeChoice === preference),
    ),
  );
  const label =
    preference === "system"
      ? "跟随系统"
      : preference === "dark"
        ? "深色"
        : "浅色";
  themeTrigger.title = `主题：${label}`;
  themeTrigger.setAttribute("aria-label", `主题：${label}`);
}
function closeThemeMenu() {
  themeMenu.hidden = true;
  themeTrigger.setAttribute("aria-expanded", "false");
}
themeTrigger.addEventListener("click", (event) => {
  event.stopPropagation();
  themeMenu.hidden = !themeMenu.hidden;
  themeTrigger.setAttribute("aria-expanded", String(!themeMenu.hidden));
});
themeChoices.forEach((choice) =>
  choice.addEventListener("click", () => {
    localStorage.setItem("plana-theme", choice.dataset.themeChoice);
    applyTheme(choice.dataset.themeChoice);
    closeThemeMenu();
  }),
);
document.addEventListener("click", (event) => {
  if (!themeMenu.hidden && !event.target.closest(".theme-control"))
    closeThemeMenu();
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") closeThemeMenu();
});
systemTheme.addEventListener?.("change", () => {
  if (themePreference === "system") applyTheme();
});
applyTheme();

poll();
setInterval(poll, 1500);
render();
