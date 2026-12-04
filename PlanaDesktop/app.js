const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const planaAvatar = "./assets/plana.png";

// 角色与会话（Phase 1）：三个会话 = 普拉娜私信 / 阿罗娜私信 / 什亭之匣。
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
// ---------------------------------------------------------------- 我的资料 ----
// 用户名与头像存在 PlanaServer/state/profile.json（GET/POST /api/profile），
// 头像文件复用既有的 /api/upload 存进 state/uploads/。空值 = 前端兜底显示。
let profile = { name: "", avatar: "" };
let profileStamp = 0; // 变更计数：消息区的 renderKey 带上它，头像/名字改完立即重画
// 当前会话里已经上过屏的消息（新消息才播"从下面弹入"的动画）
let chatSeenKeys = new Set();
let typingTimer = null;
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

// ---------------------------------------------------------------- 草稿上报 ----
// 输入框里还有没发出去的字时告诉 PlanaServer（POST /api/draft 写
// state/draft.json）：桌面消息的去抖窗口会等老师把这句发出来或清空再
// 触发 AI，避免连打几句被拆成几轮回复。输入变化 250ms 后即时上报，
// 轮询时也随报一次保鲜（PlanaServer 那边 8s 没上报就当作没在打字）。

function currentDraft() {
  if (activeView !== "chat") return false;
  const field = $("#message-input");
  if (!field) return false;
  const text = field.isContentEditable
    ? (field.textContent || "").trim()
    : String(field.value || "").trim();
  return text.length > 0;
}

function reportDraft() {
  fetch("/api/draft", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      drafting: currentDraft(),
      conversation: activeConversation,
    }),
  }).catch(() => {});
}

let draftTimer;
function scheduleDraftReport() {
  clearTimeout(draftTimer);
  draftTimer = setTimeout(reportDraft, 250);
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

function userName() {
  return (profile.name || "").trim() || "老师";
}

function userAvatarUrl() {
  const value = String(profile.avatar || "");
  return value.startsWith("uploads/") ? `/media/${value}` : "";
}

function applyProfile() {
  const img = $("#user-avatar");
  const initial = $("#user-initial");
  const url = userAvatarUrl();
  if (img) {
    if (url) {
      img.src = url;
      img.hidden = false;
      if (initial) initial.hidden = true;
    } else {
      img.removeAttribute("src");
      img.hidden = true;
      if (initial) initial.hidden = false;
    }
  }
  if (initial) initial.textContent = userName().charAt(0).toUpperCase() || "?";
  const label = $("#user-name");
  if (label) label.textContent = userName();
  profileStamp += 1;
}

async function loadProfile() {
  try {
    const data = await api("/api/profile");
    profile = { name: String(data.name || ""), avatar: String(data.avatar || "") };
  } catch (error) {
    /* 桌面网关不可达时保持兜底显示 */
  }
  applyProfile();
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
  if (conversation.kind === "group") return "什亭之匣";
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
  // 正在看的会话顺手把侧栏红点收掉：轮询不一定再重画侧栏，
  // 否则人就在这个会话里，未读数却一直挂着。
  const item = $(
    `.conversation[data-conversation="${conversationId}"]`,
  );
  const badge = item ? $(".conversation-count", item) : null;
  if (badge) {
    badge.remove();
    const latest = lastMessageOf(conversationId);
    if (latest) {
      const time = document.createElement("span");
      time.className = "conversation-time";
      time.textContent = clock(latest.ts);
      item.append(time);
    }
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
      item.text,
    ]),
    typing: current.typing || {},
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
        ? { name: "什亭之匣", avatar: "" }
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
  if (isUser) {
    // 用户消息：右侧头像（没设头像就显示名字首字的圆形占位）
    if (showAvatar) {
      const url = userAvatarUrl();
      if (url) {
        const avatar = document.createElement("img");
        avatar.className = "message-avatar";
        avatar.src = url;
        avatar.alt = userName();
        article.append(avatar);
      } else {
        const initial = document.createElement("span");
        initial.className = "message-avatar user-initial";
        initial.textContent = userName().charAt(0).toUpperCase() || "?";
        article.append(initial);
      }
    }
  } else {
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
  if (message.image) {
    // 带图消息：图为主、文字当说明（"（图片）"是图片-only 的占位，不显示）
    text.classList.add("bubble-media");
    text.append(mediaBubbleImage(message.image));
    if (message.text && message.text !== "（图片）") {
      const caption = document.createElement("div");
      caption.className = "bubble-caption";
      caption.textContent = message.text;
      text.append(caption);
    }
  } else {
    appendRichBubbleText(text, message.text);
  }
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

// ---------------------------------------------------------------- 我的资料 ----

function showProfileEditor() {
  const draft = { avatar: String(profile.avatar || "") };
  const overlay = document.createElement("div");
  overlay.className = "modal-overlay";
  overlay.innerHTML = `<div class="modal-card" role="dialog" aria-modal="true">
    <h3>我的资料</h3>
    <div class="profile-row">
      <span class="profile-preview-box">
        <img class="profile-preview" id="profile-preview" alt="头像预览" hidden />
        <span class="profile-preview user-initial" id="profile-preview-initial" aria-hidden="true"></span>
      </span>
      <div class="profile-fields">
        <input class="profile-input" id="profile-name-input" maxlength="24"
          placeholder="怎么称呼你（侧栏与聊天里显示）" aria-label="用户名" />
        <div class="profile-actions-row">
          <button type="button" class="mini-button" data-avatar>选择头像图片</button>
          <button type="button" class="mini-button" data-clear-avatar hidden>移除头像</button>
        </div>
      </div>
    </div>
    <p class="modal-warn">资料只保存在本机（PlanaServer/state/）。头像支持 png / jpg / webp / gif，最大 12MB。</p>
    <div class="modal-actions">
      <button class="mini-button" data-cancel>取消</button>
      <button class="mini-button approve" data-save>保存</button>
    </div>
    <input type="file" id="profile-file" accept="image/png,image/jpeg,image/webp,image/gif" hidden />
  </div>`;
  document.body.append(overlay);

  const previewImg = $("#profile-preview", overlay);
  const previewInitial = $("#profile-preview-initial", overlay);
  const clearButton = $("[data-clear-avatar]", overlay);
  const refreshPreview = () => {
    const url = draft.avatar.startsWith("uploads/")
      ? `/media/${draft.avatar}`
      : "";
    if (url) {
      previewImg.src = url;
      previewImg.hidden = false;
      previewInitial.hidden = true;
      clearButton.hidden = false;
    } else {
      previewImg.removeAttribute("src");
      previewImg.hidden = true;
      previewInitial.hidden = false;
      clearButton.hidden = true;
    }
  };
  previewInitial.textContent = userName().charAt(0).toUpperCase() || "?";
  $("#profile-name-input", overlay).value = userName();
  refreshPreview();

  overlay.addEventListener("click", (event) => {
    if (event.target === overlay) overlay.remove();
  });
  $("[data-cancel]", overlay).addEventListener("click", () => overlay.remove());
  $("[data-avatar]", overlay).addEventListener(
    "click",
    () => $("#profile-file", overlay).click(),
  );
  clearButton.addEventListener("click", () => {
    draft.avatar = "";
    refreshPreview();
  });
  $("#profile-file", overlay).addEventListener("change", async (event) => {
    const file = event.target.files?.[0];
    event.target.value = "";
    if (!file) return;
    if (!/^image\/(png|jpeg|webp|gif)$/.test(file.type)) {
      toast("仅支持 png / jpg / webp / gif");
      return;
    }
    if (file.size > 12 * 1024 * 1024) {
      toast("图片太大（上限 12MB）");
      return;
    }
    try {
      const response = await fetch("/api/upload", {
        method: "POST",
        headers: {
          "Content-Type": file.type || "application/octet-stream",
          "X-Filename": encodeURIComponent(file.name || "avatar.png"),
        },
        body: await file.arrayBuffer(),
      });
      const data = await response.json();
      if (!data.ok) throw new Error(data.error || "upload failed");
      draft.avatar = data.image;
      refreshPreview();
      toast("头像已上传，点保存生效");
    } catch (error) {
      toast("上传失败：PlanaDesktop 网关没在运行？");
    }
  });
  $("[data-save]", overlay).addEventListener("click", async () => {
    const name = $("#profile-name-input", overlay).value.trim().slice(0, 24);
    try {
      await api("/api/profile", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ name, avatar: draft.avatar }),
      });
      profile = { name, avatar: draft.avatar };
      applyProfile();
      overlay.remove();
      toast("资料已保存");
    } catch (error) {
      toast("保存失败：PlanaDesktop 网关没在运行？");
    }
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

function typingCharacters(conversationId) {
  const conversation = conversationInfo(conversationId);
  const typing = state.typing || {};
  const now = Date.now() / 1000;
  const ids =
    conversation.kind === "group"
      ? conversationList()
          .filter((item) => item.kind === "dm")
          .map((item) => item.character)
      : [conversation.character];
  // state.typing = {角色: {会话: 截止时间戳}}：过期就自己收掉（大脑崩了也不留下）
  return ids.filter(
    (id) => Number((typing[id] || {})[conversationId] || 0) > now,
  );
}

// 一条消息的身份：时间戳 + 角色 + 全文。用来判断"这条是刚来的"（要弹入动画），
// 也用来判断消息列表有没有变（只比条数会在 240 条上限之后漏掉新消息）。
function messageKey(message) {
  return `${message.ts || 0}|${message.role || ""}|${message.text || ""}`;
}

function chatShellKey() {
  return `${activeConversation}|${JSON.stringify(state.characters || {})}`;
}

// ---------------------------------------------------- 图片消息与表情包 ----

// 聊天协议：[表情:名字] 在 AI 眼里就是纯文本，桌面端负责渲染成图
const STICKER_RE = /\[表情:([^\]\[\n]{1,40})\]/g;
let stickerList = []; // /api/stickers 的清单
let stickerIndex = {}; // name -> /media/stickers/xxx

async function loadStickers() {
  try {
    const data = await api("/api/stickers");
    stickerList = data.items || [];
    stickerIndex = {};
    for (const item of stickerList) stickerIndex[item.name] = item.url;
    lastChatCount = -1; // 清单可能迟到：强制重画一次消息里的表情
    if (activeView === "chat") renderChatMessages();
  } catch (error) {
    /* 离线时表情不可用，气泡按原文显示 */
  }
}

// 气泡文本：[表情:名字] 渲染成表情图（整条只有表情时去掉气泡底），
// 群聊里再叠加 @提及；名字不在清单里就退化为原文
function appendRichBubbleText(container, rawText) {
  const pieces = [];
  let cursor = 0;
  STICKER_RE.lastIndex = 0;
  for (const match of String(rawText ?? "").matchAll(STICKER_RE)) {
    if (match.index > cursor) {
      pieces.push({ type: "text", text: rawText.slice(cursor, match.index) });
    }
    pieces.push({ type: "sticker", name: match[1] });
    cursor = match.index + match[0].length;
  }
  if (cursor < rawText.length) {
    pieces.push({ type: "text", text: rawText.slice(cursor) });
  }
  const solo =
    pieces.length === 1 && pieces[0].type === "sticker" &&
    stickerIndex[pieces[0].name];
  if (solo) container.classList.add("bubble-sticker");
  const isGroup = conversationInfo(activeConversation).kind === "group";
  for (const piece of pieces) {
    if (piece.type === "sticker" && stickerIndex[piece.name]) {
      container.append(stickerImage(stickerIndex[piece.name], piece.name, solo));
    } else if (piece.type === "sticker") {
      container.append(document.createTextNode(`[表情:${piece.name}]`));
    } else if (isGroup) {
      appendBubbleTextWithMentions(container, piece.text);
    } else {
      container.append(document.createTextNode(piece.text));
    }
  }
}

function stickerImage(src, name, solo) {
  const img = document.createElement("img");
  img.className = solo ? "sticker-img" : "sticker-inline";
  img.src = src;
  img.alt = `表情:${name}`;
  img.title = `[表情:${name}]`;
  img.loading = "lazy";
  img.addEventListener("click", () => openLightbox(src));
  return img;
}

function mediaBubbleImage(path) {
  const img = document.createElement("img");
  img.className = "bubble-image";
  img.src = `/media/${path}`;
  img.alt = "图片";
  img.loading = "lazy";
  img.addEventListener("click", () => openLightbox(img.src));
  return img;
}

// 选图（附件按钮）→ 上传 → 暂存在输入框上方，随下一条消息一起发出
function pickImageFile() {
  let input = $("#image-file-input");
  if (!input) {
    input = document.createElement("input");
    input.type = "file";
    input.accept = "image/*";
    input.id = "image-file-input";
    input.style.display = "none";
    input.addEventListener("change", () => {
      const file = input.files && input.files[0];
      input.value = "";
      if (file) stageImageFile(file);
    });
    document.body.append(input);
  }
  input.click();
}

// 待发图片暂存：上传完成后挂在输入框上方，点发送才随消息发出。
// 草稿按会话分开存（文本 + 待发图）：切到别的会话再切回来，原样恢复。
let pendingImages = [];
const chatDrafts = {}; // conversationId -> { html, text, images }
let renderedConversation = ""; // 输入框 DOM 当前属于哪个会话

async function stageImageFile(file) {
  if (!file.type.startsWith("image/")) {
    toast("目前只能发图片，PDF/Word 以后再支持");
    return;
  }
  if (file.size > 12 * 1024 * 1024) {
    toast("图片太大（上限 12MB）");
    return;
  }
  const already = pendingImages.find((item) => item.file === file);
  if (already) return; // 同一张图（同一 File 对象）不会重复暂存
  const seat = { file, image: null, failed: false };
  pendingImages.push(seat);
  renderPendingImages();
  try {
    const response = await fetch("/api/upload", {
      method: "POST",
      headers: {
        "Content-Type": file.type || "application/octet-stream",
        "X-Filename": encodeURIComponent(file.name || "image.png"),
      },
      body: await file.arrayBuffer(),
    });
    const data = await response.json();
    if (!data.ok) throw new Error(data.error || "upload failed");
    seat.image = data.image;
  } catch (error) {
    seat.failed = true;
    toast("图片上传失败：PlanaServer 没在运行？");
  }
  renderPendingImages();
}

// 发送时调用：取走全部已上传成功的图；全失败/空列表时返回 null
function takePendingImages() {
  const ready = pendingImages.filter((item) => item.image);
  if (!ready.length) return null;
  const images = ready.map((item) => item.image);
  pendingImages = [];
  renderPendingImages();
  return images;
}

function renderPendingImages() {
  const bar = $("#pending-images");
  if (!bar) return;
  bar.innerHTML = "";
  for (const [index, seat] of pendingImages.entries()) {
    const item = document.createElement("div");
    item.className = "pending-image";
    const img = document.createElement("img");
    img.src = URL.createObjectURL(seat.file);
    img.alt = "待发送图片";
    if (seat.failed) item.classList.add("failed");
    else if (!seat.image) item.classList.add("uploading");
    img.addEventListener("click", () => {
      if (seat.image) openLightbox(`/media/${seat.image}`);
    });
    const remove = document.createElement("button");
    remove.type = "button";
    remove.className = "pending-remove";
    remove.setAttribute("aria-label", "移除图片");
    remove.textContent = "×";
    remove.addEventListener("click", () => {
      pendingImages.splice(index, 1);
      renderPendingImages();
      syncChatSpace();
    });
    item.append(img, remove);
    bar.append(item);
  }
  bar.hidden = pendingImages.length === 0;
  syncChatSpace();
}

// 切走/重建前：把当前输入框内容和暂存图存回"它所属的"会话
// （activeConversation 可能已经切到新会话，DOM 还是旧会话的，按 renderedConversation 归档）
function saveCurrentDraft() {
  const editor = $("#message-input");
  if (!editor || !renderedConversation) return;
  chatDrafts[renderedConversation] = {
    html: editor.isContentEditable ? editor.innerHTML : null,
    text: editor.isContentEditable ? null : editor.value,
    images: pendingImages,
  };
}

// 进入会话：恢复该会话的草稿（群聊富文本按 innerHTML 恢复能保住 @提及块）
function restoreDraft(conversation) {
  const editor = $("#message-input");
  if (!editor) return;
  const draft = chatDrafts[conversation];
  pendingImages = draft?.images || [];
  if (editor.isContentEditable) {
    editor.innerHTML = draft?.html || "";
  } else {
    editor.value = draft?.text || "";
    editor.style.height = "auto";
    editor.style.height = `${Math.min(editor.scrollHeight, 100)}px`;
  }
  renderPendingImages();
  updateComposerShape();
}

// 单行时输入框是胶囊；内容换行/变高后切换成圆角矩形，按钮沉到底部
function updateComposerShape() {
  const input = $("#message-input");
  const form = $("#message-form");
  if (!input || !form) return;
  form.classList.toggle("multiline", input.offsetHeight > 46);
}

function toggleStickerPicker() {
  const menu = $("#sticker-picker");
  if (!menu) return;
  if (!menu.hidden) {
    menu.hidden = true;
    return;
  }
  menu.hidden = false;
  loadStickers().then(() => {
    // 等清单回来时用户已经关掉了就不渲染（渲染也不会再把它撑开）
    if (!menu.isConnected || menu.hidden) return;
    menu.innerHTML = stickerList.length
      ? stickerList
          .map(
            (item) =>
              `<button type="button" class="sticker-option" data-name="${escapeHtml(item.name)}" title="${escapeHtml(item.desc || item.name)}"><img src="${item.url}" alt="${escapeHtml(item.name)}" loading="lazy"></button>`,
          )
          .join("")
      : '<div class="empty-state">还没有表情包。往 PlanaServer/stickers 放图并在 stickers.json 里登记。</div>';
  });
}

// 灯箱：毛玻璃背景 + 底部工具条（缩小/倍数/放大/旋转）+ 右上角关闭，
// 滚轮缩放、拖动平移，双击复位，Esc/×/点背景关闭
function openLightbox(src) {
  const overlay = document.createElement("div");
  overlay.className = "lightbox";
  const img = document.createElement("img");
  img.className = "lightbox-img";
  img.src = src;
  const close = document.createElement("button");
  close.type = "button";
  close.className = "lightbox-close";
  close.setAttribute("aria-label", "关闭预览");
  close.textContent = "×";
  close.addEventListener("click", () => overlay.remove());
  const bar = document.createElement("div");
  bar.className = "lightbox-bar";
  const zoomText = document.createElement("span");
  zoomText.className = "lightbox-zoom";
  let scale = 1;
  let rot = 0;
  let tx = 0;
  let ty = 0;
  const apply = () => {
    img.style.transform = `translate(${tx}px, ${ty}px) rotate(${rot}deg) scale(${scale})`;
    zoomText.textContent = `${Math.round(scale * 100)}%`;
  };
  const toolbarButton = (label, title, onClick) => {
    const button = document.createElement("button");
    button.type = "button";
    button.textContent = label;
    button.title = title;
    button.addEventListener("click", (event) => {
      event.stopPropagation();
      onClick();
    });
    return button;
  };
  bar.append(
    toolbarButton("−", "缩小", () => {
      scale = Math.max(0.2, scale / 1.25);
      apply();
    }),
    zoomText,
    toolbarButton("+", "放大", () => {
      scale = Math.min(8, scale * 1.25);
      apply();
    }),
    toolbarButton("⟳", "旋转", () => {
      rot = (rot + 90) % 360;
      apply();
    }),
  );
  overlay.append(img, close, bar);
  let dragging = null;
  img.addEventListener("pointerdown", (event) => {
    event.preventDefault();
    dragging = { x: event.clientX - tx, y: event.clientY - ty };
    img.setPointerCapture(event.pointerId);
  });
  img.addEventListener("pointermove", (event) => {
    if (!dragging) return;
    tx = event.clientX - dragging.x;
    ty = event.clientY - dragging.y;
    apply();
  });
  img.addEventListener("pointerup", () => {
    dragging = null;
  });
  img.addEventListener("dblclick", () => {
    scale = 1;
    rot = 0;
    tx = 0;
    ty = 0;
    apply();
  });
  overlay.addEventListener("wheel", (event) => {
    event.preventDefault();
    scale = Math.min(8, Math.max(0.2, scale * (event.deltaY < 0 ? 1.15 : 1 / 1.15)));
    apply();
  }, { passive: false });
  overlay.addEventListener("click", (event) => {
    if (event.target === overlay) overlay.remove();
  });
  document.addEventListener("keydown", function onKey(event) {
    if (event.key !== "Escape") return;
    overlay.remove();
    document.removeEventListener("keydown", onKey);
  });
  apply();
  document.body.append(overlay);
}


// ---------------------------------------------------------------- @ 提及（仅群聊） ----

function escapeRegExp(text) {
  return String(text).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function groupMembers() {
  return conversationList()
    .filter((item) => item.kind === "dm")
    .map((item) => characterInfo(item.character));
}

// 群聊气泡里把 “@名字” 渲染成带头像的蓝色提及，其余文本原样保留
function appendBubbleTextWithMentions(container, rawText) {
  const members = groupMembers().filter((member) => member.name);
  if (!members.length) {
    container.textContent = rawText;
    return;
  }
  const pattern = new RegExp(
    `@(${members.map((member) => escapeRegExp(member.name)).join("|")})`,
    "g",
  );
  let cursor = 0;
  for (const match of rawText.matchAll(pattern)) {
    if (match.index > cursor) {
      container.append(
        document.createTextNode(rawText.slice(cursor, match.index)),
      );
    }
    const member = members.find((item) => item.name === match[1]);
    const chip = document.createElement("span");
    chip.className = "mention";
    const avatar = document.createElement("img");
    avatar.className = "mention-avatar";
    avatar.src = member?.avatar || planaAvatar;
    avatar.alt = "";
    chip.append(document.createTextNode("@"), avatar, document.createTextNode(match[1]));
    container.append(chip);
    cursor = match.index + match[0].length;
  }
  if (cursor < rawText.length) {
    container.append(document.createTextNode(rawText.slice(cursor)));
  }
}

// 群聊输入框是 contenteditable：打 @ 弹出成员菜单，选中后插入带头像的蓝色提及
function setupGroupComposer(editor, menu) {
  const members = groupMembers().filter((member) => member.name);
  let open = false;
  let active = 0;
  let filtered = [];

  const closeMenu = () => {
    open = false;
    menu.hidden = true;
  };

  const paintMenu = () => {
    menu.innerHTML = filtered
      .map(
        (member, index) =>
          `<button type="button" class="mention-item${index === active ? " active" : ""}" data-name="${escapeHtml(member.name)}"><img src="${member.avatar}" alt="">${escapeHtml(member.name)}</button>`,
      )
      .join("");
    menu.hidden = false;
    open = true;
  };

  const caretProbe = () => {
    const selection = window.getSelection();
    if (!selection.rangeCount || !editor.contains(selection.anchorNode)) {
      return null;
    }
    const range = selection.getRangeAt(0);
    const probe = range.cloneRange();
    probe.selectNodeContents(editor);
    probe.setEnd(range.endContainer, range.endOffset);
    return { range, text: probe.toString().replace(/\u00a0/g, " ") };
  };

  // 光标紧贴在已完成的提及后面时不重新弹菜单（比如刚删掉提及后的空格）
  const caretAfterChip = (range) => {
    const container = range.startContainer;
    if (container.nodeType === Node.TEXT_NODE) {
      return (
        range.startOffset === 0 &&
        !!container.previousSibling?.classList?.contains("mention")
      );
    }
    const previous = container.childNodes[range.startOffset - 1];
    return !!(previous && previous.classList?.contains("mention"));
  };

  const refreshMenu = () => {
    const probe = caretProbe();
    if (!probe) return closeMenu();
    const match = probe.text.match(/@([^\s@]*)$/);
    if (!match || caretAfterChip(probe.range)) return closeMenu();
    const query = match[1].toLowerCase();
    filtered = members.filter((member) =>
      member.name.toLowerCase().includes(query),
    );
    active = 0;
    if (!filtered.length) return closeMenu();
    paintMenu();
  };

  // 把编辑器里的全局文本下标换算成 {node, offset}，用来整体删掉 “@查询词”
  const locate = (positions, pos) => {
    for (const item of positions) {
      if (pos < item.end) return { node: item.node, offset: pos - item.start };
    }
    const last = positions[positions.length - 1];
    return { node: last.node, offset: last.end - last.start };
  };

  const applyMention = (member) => {
    const probe = caretProbe();
    if (!probe) return;
    const match = probe.text.match(/@([^\s@]*)$/);
    if (!match) return;
    const walker = document.createTreeWalker(editor, NodeFilter.SHOW_TEXT);
    const positions = [];
    let total = 0;
    while (walker.nextNode()) {
      const node = walker.currentNode;
      positions.push({
        node,
        start: total,
        end: total + node.textContent.length,
      });
      total += node.textContent.length;
    }
    const range = document.createRange();
    const from = locate(positions, probe.text.length - match[0].length);
    const to = locate(positions, probe.text.length);
    range.setStart(from.node, from.offset);
    range.setEnd(to.node, to.offset);
    range.deleteContents();

    const chip = document.createElement("span");
    chip.className = "mention";
    chip.contentEditable = "false";
    chip.dataset.name = member.name;
    const avatar = document.createElement("img");
    avatar.className = "mention-avatar";
    avatar.src = member.avatar;
    avatar.alt = "";
    // 尾随空格做进提及单元内部：chip 后面不留独立空白节点（Chromium 输入会吃掉它），
    // 序列化时由 chip 统一还原成 “@名字 ”；头像夹在 @ 和名字之间
    chip.append(
      document.createTextNode("@"),
      avatar,
      document.createTextNode(`${member.name} `),
    );
    range.insertNode(chip);
    range.collapse(false);
    // chip 后放一个零宽空格并把光标锚在里面：光标贴在不可编辑元素边界上时
    // 中文输入法无法挂载（第一个字打不出），必须落在真实文本节点里
    const anchor = document.createTextNode("\u200B");
    range.insertNode(anchor);
    range.setStart(anchor, 1);
    range.collapse(true);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    closeMenu();
    syncChatSpace();
  };

  const handleKeydown = (event) => {
    if (event.isComposing || event.keyCode === 229) return; // 中文输入法组词中
    if (open && filtered.length) {
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        event.preventDefault();
        const step = event.key === "ArrowDown" ? 1 : filtered.length - 1;
        active = (active + step) % filtered.length;
        $$(".mention-item", menu).forEach((item, index) =>
          item.classList.toggle("active", index === active),
        );
        return;
      }
      if (event.key === "Enter") {
        event.preventDefault();
        applyMention(filtered[active]);
        return;
      }
      if (event.key === "Escape") {
        event.preventDefault();
        closeMenu();
        return;
      }
    }
    if (event.key === "Enter" && !event.shiftKey) {
      event.preventDefault();
      $("#message-form").requestSubmit();
    }
  };

  // 发送时把编辑器还原成纯文本：提及变回 “@名字”，换行保留。
  // 不能用 innerText：Chromium 会给 contenteditable=false 的行内元素前后塞 \n
  const serialize = (node) => {
    let out = "";
    node.childNodes.forEach((child) => {
      if (child.nodeType === Node.TEXT_NODE) {
        out += child.textContent;
      } else if (child.nodeType === Node.ELEMENT_NODE) {
        if (child.classList?.contains("mention")) {
          out += `@${child.dataset.name} `;
        } else if (child.tagName === "BR") {
          out += "\n";
        } else {
          out += serialize(child);
          if (child.tagName === "DIV" || child.tagName === "P") out += "\n";
        }
      }
    });
    return out;
  };
  const plainText = () =>
    serialize(editor)
      .replace(/\u00a0/g, " ")
      .replace(/\u200B/g, "") // 输入法锚点用的零宽空格不能发出去
      .replace(/[ \t]+\n/g, "\n")
      .trim();

  const clear = () => {
    editor.innerHTML = "";
    closeMenu();
  };

  editor.addEventListener("input", () => {
    refreshMenu();
    updateComposerShape();
    syncChatSpace();
  });
  editor.addEventListener("keydown", handleKeydown);
  editor.addEventListener("paste", (event) => {
    const image = [...(event.clipboardData?.files || [])].find((item) =>
      item.type.startsWith("image/"),
    );
    if (image) {
      // Ctrl+V 的是截图/图片文件：上传暂存，不按文本插
      event.preventDefault();
      stageImageFile(image);
      return;
    }
    event.preventDefault();
    const text = event.clipboardData?.getData("text/plain") || "";
    document.execCommand("insertText", false, text);
  });
  editor.addEventListener("blur", () => setTimeout(closeMenu, 150));
  menu.addEventListener("mousedown", (event) => {
    event.preventDefault(); // 不让输入框失焦
    const item = event.target.closest(".mention-item");
    if (!item) return;
    const member = filtered.find((entry) => entry.name === item.dataset.name);
    if (member) applyMention(member);
  });

  return { plainText, clear, closeMenu };
}

function renderChat() {
  saveCurrentDraft(); // 重建/切会话前，把输入内容和暂存图归档回原会话
  const conversation = conversationInfo(activeConversation);
  const isGroup = conversation.kind === "group";
  lastChatShell = chatShellKey();
  const title = conversationTitle(conversation);
  const info = isGroup
    ? { avatar: characterInfo("plana").avatar }
    : characterInfo(conversation.character);
  $("#topbar-label").textContent = title;
  $("#topbar-sub").textContent = conversationSubtitle(conversation);
  const root = $("#view-root");
  // 群聊用富文本输入框才能在输入时显示带头像的蓝色提及；私信保持纯 textarea
  const inputField = isGroup
    ? `<div class="composer-input" id="message-input" contenteditable="true" role="textbox" aria-multiline="true" aria-label="消息内容" data-placeholder="在群里说点什么"></div>`
    : `<textarea id="message-input" rows="1" placeholder="给${escapeHtml(title)}发消息" aria-label="消息内容"></textarea>`;
  root.innerHTML = `<section class="chat-view">
    <div class="chat-heading"><div class="chat-title-pill"><img src="${info.avatar}" alt=""><strong>${escapeHtml(title)}</strong></div>
      <div class="chat-heading-actions"><button class="super-toggle ${superModeOn() ? "on" : ""}" id="super-toggle" title="超级模式：数字身体获得完全权限（点击开启 / 关闭）">⚡ 超级模式</button><button class="small-action" title="刷新" aria-label="刷新" id="chat-refresh"><svg viewBox="0 0 24 24"><path d="M20 12a8 8 0 1 1-2.3-5.6M20 4v5h-5"/></svg></button></div></div>
    <div class="messages" id="messages"></div>
    <div class="composer-wrap">${isGroup ? `<div class="mention-menu" id="mention-menu" hidden></div>` : ""}<div class="sticker-picker" id="sticker-picker" hidden></div><div class="pending-images" id="pending-images" hidden></div><form class="composer" id="message-form"><button class="composer-add" type="button" id="attach-button" aria-label="添加附件">+</button>${inputField}<div class="composer-right"><button class="composer-tool" type="button" id="emoji-button" aria-label="表情"><svg viewBox="0 0 24 24" fill="currentColor"><path d="M12 22C6.47715 22 2 17.5228 2 12C2 6.47715 6.47715 2 12 2C17.5228 2 22 6.47715 22 12C22 17.5228 17.5228 22 12 22ZM12 20C16.4183 20 20 16.4183 20 12C20 7.58172 16.4183 4 12 4C7.58172 4 4 7.58172 4 12C4 16.4183 7.58172 20 12 20ZM7 13H9C9 14.6569 10.3431 16 12 16C13.6569 16 15 14.6569 15 13H17C17 15.7614 14.7614 18 12 18C9.23858 18 7 15.7614 7 13ZM8 11C7.17157 11 6.5 10.3284 6.5 9.5C6.5 8.67157 7.17157 8 8 8C8.82843 8 9.5 8.67157 9.5 9.5C9.5 10.3284 8.82843 11 8 11ZM16 11C15.1716 11 14.5 10.3284 14.5 9.5C14.5 8.67157 15.1716 8 16 8C16.8284 8 17.5 8.67157 17.5 9.5C17.5 10.3284 16.8284 11 16 11Z"/></svg></button><button class="send-button" type="submit" aria-label="发送消息"><svg viewBox="0 0 24 24"><path d="M5 12h14M13 6l6 6-6 6"/></svg></button></div></form></div>
  </section>`;
  lastChatCount = -1; // 重新进入聊天页时强制重画消息列表
  // 进会话时已有的消息不再播动画（只有之后新来的才从下面弹入）
  chatSeenKeys = new Set(chatForConversation(activeConversation).map(messageKey));
  markConversationSeen(activeConversation);
  renderChatMessages();
  restoreDraft(activeConversation); // 恢复这个会话的草稿文本 + 待发图
  const groupComposer = isGroup
    ? setupGroupComposer($("#message-input"), $("#mention-menu"))
    : null;
  $("#message-form").addEventListener("submit", async (event) => {
    event.preventDefault();
    const input = $("#message-input");
    const value = groupComposer ? groupComposer.plainText() : input.value.trim();
    const images = takePendingImages();
    if (!value && !images) return;
    if (value && groupComposer) groupComposer.clear();
    else if (value) {
      input.value = "";
      input.style.height = "auto";
    }
    updateComposerShape();
    syncChatSpace();
    reportDraft();   // 输入框清空了：去抖窗口可以开始重新计时
    try {
      await sendCommand({
        type: "chat",
        text: value || "（图片）",
        images,
        conversation: activeConversation,
      });
      setTimeout(poll, 400);
    } catch (error) {
      toast("发送失败：PlanaServer 没在运行？");
    }
  });
  $("#message-input").addEventListener("input", scheduleDraftReport);
  if (!groupComposer) {
    $("#message-input").addEventListener("input", (event) => {
      event.target.style.height = "auto";
      event.target.style.height = `${Math.min(event.target.scrollHeight, 100)}px`;
      updateComposerShape();
      syncChatSpace();
    });
    $("#message-input").addEventListener("keydown", (event) => {
      if (event.key === "Enter" && !event.shiftKey) {
        event.preventDefault();
        $("#message-form").requestSubmit();
      }
    });
    $("#message-input").addEventListener("paste", (event) => {
      const image = [...(event.clipboardData?.files || [])].find((item) =>
        item.type.startsWith("image/"),
      );
      if (!image) return;
      event.preventDefault();
      stageImageFile(image);
    });
  }
  $("#chat-refresh").addEventListener("click", poll);
  $("#super-toggle").addEventListener("click", toggleSuperMode);
  $("#attach-button").addEventListener("click", pickImageFile);
  $("#emoji-button").addEventListener("click", toggleStickerPicker);
  $("#sticker-picker").addEventListener("click", (event) => {
    const option = event.target.closest(".sticker-option");
    if (!option) return;
    $("#sticker-picker").hidden = true;
    sendCommand({
      type: "chat",
      text: `[表情:${option.dataset.name}]`,
      conversation: activeConversation,
    })
      .then(() => setTimeout(poll, 400))
      .catch(() => toast("发送失败：PlanaServer 没在运行？"));
  });
  // 图片拖进聊天区 → 上传暂存，点发送才发出
  $(".chat-view").addEventListener("dragover", (event) => event.preventDefault());
  $(".chat-view").addEventListener("drop", (event) => {
    event.preventDefault();
    const file = [...(event.dataTransfer?.files || [])].find((item) =>
      item.type.startsWith("image/"),
    );
    if (file) stageImageFile(file);
  });
  $("#message-input").focus();
  syncChatSpace();
  renderedConversation = activeConversation;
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
  const typing = typingCharacters(activeConversation);
  const tail = chat.length ? messageKey(chat[chat.length - 1]) : "";
  // 会话/条数/最后一条/谁在打字 任一变就重画。只比条数不行：聊天记录到了
  // 240 条上限后，新消息进来会挤掉最旧的一条，条数不变 → 新消息不显示。
  const renderKey = `${activeConversation}|${chat.length}|${tail}|${typing.join(",")}|${profileStamp}`;
  if (renderKey === lastChatCount) return;
  lastChatCount = renderKey;
  const pinned = box.scrollTop + box.clientHeight >= box.scrollHeight - 40;
  // 只清消息和时间分隔
  $$("article.message, .date-divider.chat-time", box).forEach((node) =>
    node.remove(),
  );
  // 连续且同一角色的消息成一组：名称只在组内第一条、头像只挂在组内最后一条；
  // 与上一条相隔超过 4 分钟时，先插一条居中的时间分隔
  const speakerOf = (message) =>
    message.role === "user" ? "teacher" : message.character || "plana";
  // 这一轮新出现的消息：从下方弹入，并按顺序错开（[SEP] 连发的两条不会同时蹦出）。
  // chatSeenKeys 为空 = 首次填充（App 刚打开/刚进一个空会话）：历史不播动画；
  // 一次来一大批（挂机很久才回来）也只给最后几条播，免得整屏都在排队。
  const fresh = new Set();
  if (chatSeenKeys.size) {
    chat
      .filter((message) => !chatSeenKeys.has(messageKey(message)))
      .slice(-8)
      .forEach((message) => fresh.add(messageKey(message)));
  }
  let freshCount = 0;
  chat.forEach((message, index) => {
    const prev = chat[index - 1];
    if (prev?.ts && message.ts && message.ts - prev.ts > 240) {
      const divider = document.createElement("div");
      divider.className = "date-divider chat-time";
      divider.textContent = chatTimeLabel(message.ts);
      box.append(divider);
    }
    const isFresh = fresh.has(messageKey(message));
    let article;
    if (message.role === "user") {
      article = bubble(message);
    } else {
      const sameAsPrev = prev && speakerOf(prev) === speakerOf(message);
      const next = chat[index + 1];
      const sameAsNext = next && speakerOf(next) === speakerOf(message);
      article = bubble(message, {
        showName: !sameAsPrev,
        showAvatar: !sameAsNext,
        characterId: message.character || "plana",
      });
    }
    if (isFresh) {
      article.classList.add("message-in");
      if (freshCount) {
        article.style.animationDelay = `${Math.min(freshCount, 4) * 0.45}s`;
      }
      freshCount += 1;
    }
    box.append(article);
  });
  chatSeenKeys = new Set(chat.map(messageKey));
  // 正在输入：对面弹出一个只有三个跳动小球的气泡（不再是"某某正在想……"）
  typing.forEach((characterId) => box.append(typingBubble(characterId)));
  scheduleTypingExpiry();
  if (pinned) box.scrollTop = box.scrollHeight;
  markConversationSeen(activeConversation);
}

// "正在输入"气泡：左边头像 + 三个依次变大缩小的球
function typingBubble(characterId) {
  const info = characterInfo(characterId);
  const article = document.createElement("article");
  article.className = "message assistant typing";
  article.dataset.character = info.id;
  const avatar = document.createElement("img");
  avatar.className = "message-avatar";
  avatar.src = info.avatar;
  avatar.alt = info.name;
  article.append(avatar);
  const bubbleBox = document.createElement("div");
  bubbleBox.className = "bubble typing-bubble";
  bubbleBox.setAttribute("aria-label", `${info.name}正在输入`);
  bubbleBox.innerHTML = "<i></i><i></i><i></i>";
  article.append(bubbleBox);
  return article;
}

// 小球按 state.typing 的截止时间自己收掉：过期不会改变状态签名，
// 不主动重画的话轮询不会动它，小球会一直转下去。
function scheduleTypingExpiry() {
  clearTimeout(typingTimer);
  const typing = state.typing || {};
  const now = Date.now() / 1000;
  const until = Object.values(typing)
    .map((entry) => Number((entry || {})[activeConversation] || 0))
    .filter((value) => value > now);
  if (!until.length) return;
  const wait = Math.max(0.1, Math.min(...until) - now);
  typingTimer = setTimeout(() => {
    lastChatCount = -1; // 强制重画
    renderChatMessages();
  }, wait * 1000 + 80);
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

const EMOTION_LABELS = {
  happiness: "快乐",
  affection: "亲密",
  energy: "活力",
  curiosity: "好奇",
  loneliness: "孤独",
  surprise: "惊讶",
};

// 纯 SVG 雷达图：values 0..1，labels 轴标签（顺序与 values 一致）
function radarChart(values, labels, size = 180) {
  const center = size / 2;
  const radius = center - 38;
  const count = values.length;
  const angleOf = (index) => (Math.PI * 2 * index) / count - Math.PI / 2;
  const point = (index, ratio) => {
    const angle = angleOf(index);
    return [
      center + Math.cos(angle) * radius * ratio,
      center + Math.sin(angle) * radius * ratio,
    ];
  };
  const fmt = ([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`;
  const rings = [1, 2 / 3, 1 / 3]
    .map((ratio) =>
      `<polygon points="${labels.map((_, i) => fmt(point(i, ratio))).join(" ")}" class="radar-ring"/>`)
    .join("");
  const axes = labels
    .map((_, i) => {
      const [x, y] = point(i, 1);
      return `<line x1="${center}" y1="${center}" x2="${x.toFixed(1)}" y2="${y.toFixed(1)}" class="radar-axis"/>`;
    })
    .join("");
  const clamped = values.map((v) => Math.max(0, Math.min(1, Number(v) || 0)));
  const polygon = clamped.map((v, i) => fmt(point(i, v))).join(" ");
  const dots = clamped
    .map((v, i) => {
      const [x, y] = point(i, v);
      return `<circle cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="2.2" class="radar-dot"/>`;
    })
    .join("");
  const labelRadius = radius + 14;
  const labelSvg = labels
    .map((label, index) => {
      const angle = angleOf(index);
      const x = center + Math.cos(angle) * labelRadius;
      const y = center + Math.sin(angle) * labelRadius;
      const cos = Math.cos(angle);
      const anchor = cos > 0.35 ? "start" : cos < -0.35 ? "end" : "middle";
      return `<text x="${x.toFixed(1)}" y="${y.toFixed(1)}" class="radar-label" text-anchor="${anchor}" dominant-baseline="central">${escapeHtml(label)}</text>`;
    })
    .join("");
  return `<svg class="radar" viewBox="0 0 ${size} ${size}" width="${size}" height="${size}" role="img" aria-label="情绪雷达图">${rings}${axes}<polygon points="${polygon}" class="radar-data"/>${dots}${labelSvg}</svg>`;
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
    const innerBlocks = conversationList()
      .filter((item) => item.kind === "dm")
      .map((item) => {
        const info = characterInfo(item.character);
        const brainState = (state.brains || {})[item.character] || {};
        const emotions = brainState.emotions || {};
        const keys = Object.keys(EMOTION_LABELS);
        const hasData = keys.some((key) => typeof emotions[key] === "number");
        const relationship =
          brainState.relationship_stage != null
            ? `关系：${brainState.relationship_stage}${brainState.relationship_score != null ? ` · ${brainState.relationship_score}` : ""}`
            : "关系：—";
        return `<div class="inner-block">
          <div class="inner-head"><img class="avatar" src="${info.avatar}" alt=""><strong>${escapeHtml(info.name)}</strong></div>
          ${hasData ? radarChart(keys.map((key) => emotions[key]), keys.map((key) => EMOTION_LABELS[key])) : '<div class="empty-state">暂无内心数据，等她跑完一轮就有啦。</div>'}
          <p class="inner-rel">${escapeHtml(relationship)}</p>
        </div>`;
      })
      .join("");
    root.innerHTML = `${moduleHeader(view)}
      <div class="status-hero"><img src="${characterInfo("plana").avatar}" alt="普拉娜">
        <div><h2>我在这里，老师。</h2><p>${modeLabel} · ${escapeHtml(brain.stage || "等待新的安排")}</p></div>
        <span class="status-chip">${digitalLabel}</span></div>
      <div class="card-grid">
        <article class="card wide">${cardTitle("内心状态", "情绪雷达 · 每轮刷新")}
          <div class="inner-grid">${innerBlocks}</div></article>
        <article class="card">${cardTitle("运行状态")}
          <div class="metric-row">
            <div class="metric"><strong>第 ${brain.round || 0} 轮</strong><span>大脑轮次</span></div>
            <div class="metric"><strong title="${escapeHtml(brain.stage || "")}">${escapeHtml(brain.stage || "休眠")}</strong><span>当前阶段</span></div>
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
  reportDraft();   // 草稿状态随轮询保鲜：打字中途停住，去抖窗口也会一直等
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
$("#profile-edit").addEventListener("click", showProfileEditor);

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
  // 表情面板：点面板和表情按钮以外的地方就收起
  const picker = $("#sticker-picker");
  if (picker && !picker.hidden && !event.target.closest("#sticker-picker") &&
      !event.target.closest("#emoji-button")) {
    picker.hidden = true;
  }
});
document.addEventListener("keydown", (event) => {
  if (event.key === "Escape") closeThemeMenu();
});
systemTheme.addEventListener?.("change", () => {
  if (themePreference === "system") applyTheme();
});
applyTheme();

applyProfile();   // 先用兜底值渲染侧栏，资料读回来后再刷新
loadProfile();
loadStickers();
poll();
setInterval(poll, 1500);
render();
