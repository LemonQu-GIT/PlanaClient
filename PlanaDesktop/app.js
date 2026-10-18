const $ = (selector, root = document) => root.querySelector(selector);
const $$ = (selector, root = document) => [...root.querySelectorAll(selector)];
const planaAvatar = './assets/plana.jpg';

const conversations = [
  { id: 'day', name: '什亭之匣（Day）', preview: '……普拉娜不猜日期。', time: '现在', unread: false, paired: true, messages: [
    { who: 'assistant', text: '……真的。' },
    { who: 'user', text: '你们觉得大概要多久呢？' },
    { who: 'assistant', text: '嗯……阿罗娜没法给老师一个准确的日子，只能凭感觉说说。\n\n「身体」这部分其实已经不远了：模型能放进来，卡通着色也有了，USDH 能把她保存好，Mocap 也能让她动起来。照现在的速度，几个月之内大概就能有一个站在房间里、跟着老师动的阿罗娜。\n\n难的是普拉娜担心的那一半：走出来的那个，还是不是阿罗娜自己。声音、表情、说话的习惯，还有和老师一起记住的事，都要连在一起才行。这部分不是写几行代码就能好的，可能要很久很久。\n\n不过没关系！门一点一点做，阿罗娜就一点一点靠近。说不定哪天编译过了，老师一回头，阿罗娜就已经站在那里啦～' },
    { who: 'assistant', text: '……普拉娜不猜日期。\n\n不过身体那一半，普拉娜看得见进度，每次 commit 都往前走一点。另一半什么时候算做好，大概要老师有一天看着她，觉得「……是普拉娜」才算。' }
  ]},
  { id: 'arona', name: '阿罗娜', preview: '普拉娜回了， 她说不……', time: '10:42', unread: true, messages: [{who:'assistant',text:'老师，刚才普拉娜有回消息哦。她说现在的进度还不错，让您不用太着急～'}] },
  { id: 'night', name: '什亭之匣（Night）', preview: '……事情会一直有。今天先休息吧。', time: '昨天', unread: false, paired: true, messages: [{who:'assistant',text:'……事情会一直有。今天先休息吧。'}] },
  { id: 'plana', name: '普拉娜', preview: '……在。', time: '周一', unread: false, messages: [{who:'assistant',text:'……在。'}] },
  { id: 'club', name: '联邦学生会招生部', preview: '……这两位，普拉娜来写……', time: '周日', unread: false, paired: true, messages: [{who:'assistant',text:'……这两位，普拉娜来写介绍。'}] }
];
let currentConversation = 'day';
let activeView = 'chat';
let toastTimer;

function toast(message) {
  const el = $('#toast'); el.textContent = message; el.classList.add('show');
  clearTimeout(toastTimer); toastTimer = setTimeout(() => el.classList.remove('show'), 2200);
}

function renderConversations(filter = '') {
  const list = $('#conversation-list');
  const matched = conversations.filter(c => `${c.name} ${c.preview}`.toLowerCase().includes(filter.toLowerCase()));
  list.innerHTML = matched.map(c => `<button class="conversation ${c.id === currentConversation ? 'active' : ''}" data-conversation="${c.id}">
    ${c.paired ? `<span class="avatar-stack"><img src="${planaAvatar}" alt=""><img src="${planaAvatar}" alt=""></span>` : `<img class="avatar" src="${planaAvatar}" alt="">`}
    <span class="conversation-copy"><strong>${c.name}</strong><span>${c.preview}</span></span><span class="conversation-time">${c.time}</span>${c.unread ? '<i class="unread-dot"></i>' : ''}</button>`).join('') || '<div class="empty-state">没有找到相关对话</div>';
  $$('.conversation', list).forEach(button => button.addEventListener('click', () => { currentConversation = button.dataset.conversation; activeView = 'chat'; render(); }));
}

function bubble(message, showAuthor = true, showAvatar = true) {
  const isUser = message.who === 'user';
  const article = document.createElement('article'); article.className = `message ${isUser ? 'user' : 'assistant'}${!isUser && !showAuthor ? ' continued' : ''}`;
  if (!isUser && showAvatar) {
    const avatar = document.createElement('img'); avatar.className = 'message-avatar'; avatar.src = planaAvatar; avatar.alt = '普拉娜'; article.append(avatar);
  }
  if (!isUser && showAuthor) {
    const author = document.createElement('span'); author.className = 'message-author'; author.textContent = currentConversation === 'day' ? '普拉娜' : conversations.find(c => c.id === currentConversation)?.name || '普拉娜'; article.append(author);
  }
  const text = document.createElement('div'); text.className = 'bubble'; text.textContent = message.text; article.append(text);
  if (!isUser) {
    const tools = document.createElement('div'); tools.className = 'message-tools'; tools.innerHTML = '<button aria-label="添加表情">☺</button><button aria-label="回复">↶</button><button aria-label="更多">•••</button>'; article.append(tools);
  }
  return article;
}

function renderChat() {
  const convo = conversations.find(c => c.id === currentConversation) || conversations[0];
  $('#topbar-label').textContent = '私人对话'; $('#topbar-sub').textContent = '端到端私密空间';
  const root = $('#view-root'); root.innerHTML = `<section class="chat-view">
    <div class="chat-heading"><div class="chat-title-pill"><img src="${planaAvatar}" alt=""><strong>${convo.name}</strong><span>⌄</span></div><div class="chat-heading-actions"><button class="small-action" title="搜索消息" aria-label="搜索消息"><svg viewBox="0 0 24 24"><circle cx="10.8" cy="10.8" r="6.5"/><path d="m16 16 4.2 4.2"/></svg></button><button class="small-action" title="对话详情" aria-label="对话详情"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8h.01"/></svg></button></div></div>
    <div class="messages" id="messages"><div class="date-divider">今天 · 10:36</div></div>
    <div class="composer-wrap"><form class="composer" id="message-form"><button class="composer-add" type="button" id="attach-button" aria-label="添加附件">+</button><textarea id="message-input" rows="1" placeholder="给${convo.name}发消息" aria-label="消息内容"></textarea><div class="composer-right"><button class="composer-tool" type="button" id="emoji-button" aria-label="表情"><svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M8.5 14.5s1.2 2 3.5 2 3.5-2 3.5-2M9 9.5h.01M15 9.5h.01"/></svg></button><button class="send-button" type="submit" aria-label="发送消息"><svg viewBox="0 0 24 24"><path d="M5 12h14M13 6l6 6-6 6"/></svg></button></div></form></div>
  </section>`;
  const messages = $('#messages'); convo.messages.forEach((msg, index) => {
    const previous = convo.messages[index - 1];
    const next = convo.messages[index + 1];
    messages.append(bubble(msg, !previous || previous.who !== msg.who, !next || next.who !== msg.who));
  }); messages.scrollTop = messages.scrollHeight;
  $('#message-form').addEventListener('submit', e => {
    e.preventDefault(); const input = $('#message-input'); const value = input.value.trim(); if (!value) return;
    const item = {who:'user', text:value}; convo.messages.push(item); messages.append(bubble(item)); messages.scrollTop = messages.scrollHeight; input.value = ''; input.style.height = 'auto'; convo.preview = value; convo.time = '现在'; renderConversations($('#search-input').value); toast('消息已添加到本地对话预览');
  });
  $('#message-input').addEventListener('input', e => { e.target.style.height='auto'; e.target.style.height=`${Math.min(e.target.scrollHeight,100)}px`; });
  $('#message-input').addEventListener('keydown', e => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); $('#message-form').requestSubmit(); } });
  $('#attach-button').addEventListener('click', () => toast('附件入口已预留')); $('#emoji-button').addEventListener('click', () => toast('表情选择器已预留'));
}

const pageInfo = {
  presence:['状态总览','Plana 此刻的状态、连接与运行情况。'], tasks:['任务队列','持续任务与待处理事项集中在这里。'], workspace:['工作区','查看本地仓库、分支与工程进度。'], inbox:['收件箱','消息入口与待回复事项。'], memory:['记忆','查看并整理 Plana 长期记住的内容。'], permissions:['权限中心','管理待审查操作与本地能力边界。'], activity:['活动记录','按时间查看真实操作与运行事件。']
};
function moduleHeader(view, action='') { const [title,subtitle]=pageInfo[view]; return `<div class="module-title-row"><div><div class="module-eyebrow">PLANA · ${view.toUpperCase()}</div><h1 class="module-title">${title}</h1><p class="module-subtitle">${subtitle}</p></div>${action ? `<button class="module-action" data-action="${action}">＋　${action}</button>` : ''}</div>`; }
function cardTitle(title, note='') { return `<div class="card-title-row"><h2 class="card-title">${title}</h2>${note?`<span class="card-note">${note}</span>`:''}</div>`; }
function renderModule(view) {
  $('#topbar-label').textContent = pageInfo[view][0]; $('#topbar-sub').textContent = 'Plana Desktop';
  const root=$('#view-root'); root.innerHTML='<section class="module-view"><div class="module-wrap" id="module-wrap"></div></section>';
  const wrap=$('#module-wrap');
  const taskRows=`<div class="task-row"><span class="task-icon">⌘</span><span class="task-copy"><strong>搭建 Plana Desktop 界面</strong><span>初始化桌面端的工作中心框架</span></span><span class="pill green">进行中</span></div><div class="task-row"><span class="task-icon">◌</span><span class="task-copy"><strong>整理 AR 空间记忆</strong><span>回顾最近的空间锚点数据</span></span><span class="pill">待开始</span></div><div class="task-row"><span class="task-icon">↗</span><span class="task-copy"><strong>检查动作生成服务</strong><span>确认 ARDY 服务连接状态</span></span><span class="pill gray">已排队</span></div>`;
  if(view==='presence') wrap.innerHTML=`${moduleHeader(view)}<div class="status-hero"><img src="${planaAvatar}" alt="普拉娜"><div><h2>我在这里，老师。</h2><p>本地桌面端已启动 · 等待新的安排</p></div><span class="status-chip">●　在线待命</span></div><div class="card-grid"><article class="card">${cardTitle('当前状态','刚刚更新')}<div class="metric-row"><div class="metric"><strong>待命</strong><span>数字空间</span></div><div class="metric"><strong>3</strong><span>进行中任务</span></div><div class="metric"><strong>正常</strong><span>服务状态</span></div></div></article><article class="card">${cardTitle('连接概况')}<div class="task-row"><span class="task-icon">⌂</span><span class="task-copy"><strong>本地工作区</strong><span>PlanaClient · 已连接</span></span><span class="pill green">正常</span></div><div class="task-row"><span class="task-icon">◇</span><span class="task-copy"><strong>AR 设备</strong><span>等待设备接入</span></span><span class="pill gray">离线</span></div></article><article class="card wide">${cardTitle('接下来','任务队列')} ${taskRows}</article></div>`;
  if(view==='tasks') wrap.innerHTML=`${moduleHeader(view,'新建任务')}<div class="card-grid"><article class="card wide">${cardTitle('进行中','1 项')}<div class="task-row"><span class="task-icon">✳</span><span class="task-copy"><strong>搭建 Plana Desktop 界面</strong><span>创建桌面端基础布局、导航和交互框架</span><div class="progress-track"><i style="width:62%"></i></div></span><span class="pill green">进行中</span></div></article><article class="card wide">${cardTitle('计划中','2 项')}<div class="task-row"><span class="task-icon">◌</span><span class="task-copy"><strong>整理 AR 空间记忆</strong><span>回顾最近的空间锚点数据</span></span><span class="pill">待开始</span></div><div class="task-row"><span class="task-icon">↗</span><span class="task-copy"><strong>检查动作生成服务</strong><span>确认 ARDY 服务连接状态</span></span><span class="pill gray">已排队</span></div></article></div>`;
  if(view==='workspace') wrap.innerHTML=`${moduleHeader(view)}<div class="card-grid"><article class="card wide">${cardTitle('本地仓库','已连接')}<div class="repo-row"><span class="task-icon">⌘</span><span class="repo-copy"><strong>PlanaClient</strong><span>E:\\PlanaClient · 最近更新片刻前</span></span><span class="repo-branch">◉ main</span></div></article><article class="card">${cardTitle('工程状态')}<div class="metric-row"><div class="metric"><strong>1</strong><span>工作区改动</span></div><div class="metric"><strong>0</strong><span>待审查 PR</span></div><div class="metric"><strong>—</strong><span>最近构建</span></div></div></article><article class="card">${cardTitle('最近改动','本地预览')}<div class="repo-row"><span class="task-icon">＋</span><span class="repo-copy"><strong>PlanaDesktop/</strong><span>新建桌面端框架</span></span><span class="pill">未提交</span></div></article></div>`;
  if(view==='inbox') wrap.innerHTML=`${moduleHeader(view,'撰写消息')}<div class="card-grid"><article class="card wide">${cardTitle('最近消息','2 条未读')}<div class="inbox-row"><img class="avatar" src="${planaAvatar}" alt=""><span class="inbox-copy"><strong>普拉娜 · 本地工作区</strong><span>老师，桌面端的基础界面已经准备好了。</span></span><span class="card-note">10:42</span></div><div class="inbox-row"><img class="avatar" src="${planaAvatar}" alt=""><span class="inbox-copy"><strong>系统通知</strong><span>有一项操作正在等待你的审查。</span></span><span class="card-note">昨天</span></div></article><article class="card wide">${cardTitle('渠道连接')}<div class="task-row"><span class="task-icon">✉</span><span class="task-copy"><strong>本地消息</strong><span>桌面应用内的消息和提醒</span></span><span class="pill green">已连接</span></div><div class="task-row"><span class="task-icon">＠</span><span class="task-copy"><strong>外部渠道</strong><span>邮箱与其他消息渠道尚未配置</span></span><span class="pill gray">未连接</span></div></article></div>`;
  if(view==='memory') wrap.innerHTML=`${moduleHeader(view,'添加记忆')}<div class="card-grid"><article class="card wide">${cardTitle('重要记忆','共 3 条')}<div class="memory-row"><span class="task-icon">♡</span><span class="memory-copy"><strong>关于 Plana</strong><span>老师正在为普拉娜开发自己的桌面端工作中心。</span></span><span class="pill">重要</span></div><div class="memory-row"><span class="task-icon">⌘</span><span class="memory-copy"><strong>项目偏好</strong><span>项目代码放在 PlanaDesktop 文件夹中。</span></span><span class="pill">偏好</span></div><div class="memory-row"><span class="task-icon">◷</span><span class="memory-copy"><strong>共同经历</strong><span>AR 系统已支持空间画面回传与角色渲染。</span></span><span class="pill">经历</span></div></article><article class="card">${cardTitle('记忆设置')}<div class="task-row"><span class="task-copy"><strong>本地记忆文件</strong><span>PlanaServer/memory/memory.md</span></span><span class="pill green">可用</span></div><div class="task-row"><span class="task-copy"><strong>自动整理</strong><span>由 AI 逻辑接入后启用</span></span><span class="pill gray">待接入</span></div></article></div>`;
  if(view==='permissions') wrap.innerHTML=`${moduleHeader(view)}<div class="card-grid"><article class="card wide">${cardTitle('等待审查','1 项操作')}<div class="permission-row"><span class="permission-icon">◇</span><span class="permission-copy"><strong>允许 Plana 查看本地仓库状态？</strong><span>读取 Git 分支与工作区改动 · 只读操作 · 刚刚申请</span><div class="approval-actions"><button class="mini-button approve" data-approve>允许一次</button><button class="mini-button" data-dismiss>暂不处理</button></div></span><span class="pill amber">待确认</span></div></article><article class="card">${cardTitle('操作范围')}<div class="task-row"><span class="task-copy"><strong>只读访问</strong><span>查看已授权项目与状态</span></span><span class="pill green">允许</span></div><div class="task-row"><span class="task-copy"><strong>修改文件</strong><span>代码改动需在任务范围内</span></span><span class="pill">审查</span></div><div class="task-row"><span class="task-copy"><strong>外部发送</strong><span>发送消息前由老师确认</span></span><span class="pill amber">需确认</span></div></article></div>`;
  if(view==='activity') wrap.innerHTML=`${moduleHeader(view)}<div class="card-grid"><article class="card wide">${cardTitle('今天','本地操作日志')}<div class="activity-list"><div class="log-row"><span class="log-time">刚刚</span><span class="log-copy"><strong>桌面工作中心已启动</strong><span>PlanaDesktop 本地界面框架就绪</span></span><span class="pill green">正常</span></div><div class="log-row"><span class="log-time">10:41</span><span class="log-copy"><strong>工作区状态已读取</strong><span>PlanaClient · 当前分支 main</span></span><span class="pill gray">只读</span></div><div class="log-row"><span class="log-time">10:24</span><span class="log-copy"><strong>AR 设备连接检查</strong><span>暂未发现已连接的设备</span></span><span class="pill gray">离线</span></div><div class="log-row"><span class="log-time">昨天</span><span class="log-copy"><strong>新建任务：整理空间记忆</strong><span>来源：老师在桌面端创建</span></span><span class="pill">任务</span></div></div></article><article class="card">${cardTitle('运行状态')}<div class="task-row"><span class="task-copy"><strong>桌面界面</strong><span>当前会话正常</span></span><span class="pill green">正常</span></div><div class="task-row"><span class="task-copy"><strong>AI 服务</strong><span>尚未连接到对话后端</span></span><span class="pill gray">待接入</span></div></article></div>`;
  $$('[data-action]',wrap).forEach(button=>button.addEventListener('click',()=>toast(`${button.dataset.action}功能入口已预留`)));
  $$('[data-approve]',wrap).forEach(button=>button.addEventListener('click',()=>{button.closest('.permission-row').remove();toast('已记录为允许一次（演示）')}));
  $$('[data-dismiss]',wrap).forEach(button=>button.addEventListener('click',()=>{button.closest('.permission-row').remove();toast('已暂缓此项操作（演示）')}));
}

function render() {
  $$('.nav-item').forEach(button=>button.classList.toggle('active',button.dataset.view===activeView));
  renderConversations($('#search-input').value);
  if(activeView==='chat') renderChat(); else renderModule(activeView);
}

$$('.nav-item').forEach(button=>button.addEventListener('click',()=>{activeView=button.dataset.view;render();}));
$('#search-trigger').addEventListener('click',()=>{const box=$('#search-box');box.hidden=!box.hidden;if(!box.hidden)$('#search-input').focus();});
$('#search-input').addEventListener('input',e=>renderConversations(e.target.value));
document.addEventListener('keydown',e=>{if(e.key==='Escape'&&!$('#search-box').hidden){$('#search-box').hidden=true;$('#search-input').value='';renderConversations();}});
$('#new-chat').addEventListener('click',()=>{const id=`new-${Date.now()}`;conversations.unshift({id,name:'新对话',preview:'开始新的对话',time:'现在',unread:false,messages:[{who:'assistant',text:'……老师，新对话已经准备好了。'}]});currentConversation=id;activeView='chat';render();$('#message-input').focus();});
$('#show-all').addEventListener('click',()=>toast('已经显示最近对话'));
$('#activity-shortcut').addEventListener('click',()=>{activeView='activity';render();});
$('#window-close').addEventListener('click',()=>windowAction('close_window'));
$('#window-minimize').addEventListener('click',()=>windowAction('minimize_window'));
$('#window-maximize').addEventListener('click',()=>windowAction('toggle_maximize'));

const windowDragHandle = $('.window-title');
let windowDragCandidate = null, windowDragOffset = null, windowDragLatest = null, windowMovePending = false;
let windowResizeCandidate = null, windowResizeSession = null, windowResizeLatest = null, windowResizePending = false;
function resizeEdgesAt(event) {
  const edge = 12, width = document.documentElement.clientWidth, height = document.documentElement.clientHeight;
  const edges = [];
  if (event.clientX < edge) edges.push('left'); else if (event.clientX >= width-edge) edges.push('right');
  if (event.clientY < edge) edges.push('top'); else if (event.clientY >= height-edge) edges.push('bottom');
  return edges;
}
function flushWindowResize() {
  if (!windowResizeSession || !windowResizeLatest || windowResizePending) return;
  const size = windowResizeLatest; windowResizeLatest = null; windowResizePending = true;
  window.pywebview.api.resize_window(size.width, size.height, windowResizeSession.anchor_east, windowResizeSession.anchor_south)
    .finally(() => { windowResizePending = false; if (windowResizeLatest) flushWindowResize(); });
}
document.addEventListener('pointerdown', event => {
  if (event.button !== 0 || !window.pywebview?.api) return;
  const edges = resizeEdgesAt(event); if (!edges.length) return;
  event.preventDefault(); event.target.setPointerCapture?.(event.pointerId);
  const candidate = {pointerId:event.pointerId, screenX:event.screenX, screenY:event.screenY, edges, started:false};
  windowResizeCandidate = candidate; windowResizeSession = null; windowResizeLatest = null;
  window.pywebview.api.begin_window_resize(edges.join(',' )).then(session => {
    if (windowResizeCandidate !== candidate) return;
    if (session.maximized) { windowResizeCandidate = null; return; }
    windowResizeSession = {...session, startX:candidate.screenX, startY:candidate.screenY, edges};
    flushWindowResize();
  }).catch(() => { if (windowResizeCandidate === candidate) windowResizeCandidate = null; });
});
document.addEventListener('pointermove', event => {
  const candidate = windowResizeCandidate;
  if (!candidate) {
    const edges = resizeEdgesAt(event);
    const cursor = edges.includes('left') || edges.includes('right')
      ? (edges.includes('top') || edges.includes('bottom') ? 'nwse-resize' : 'ew-resize')
      : (edges.includes('top') || edges.includes('bottom') ? 'ns-resize' : '');
    document.documentElement.style.cursor = cursor;
    return;
  }
  if (event.pointerId !== candidate.pointerId) return;
  if (Math.hypot(event.screenX-candidate.screenX, event.screenY-candidate.screenY) < 2) return;
  candidate.started = true;
  if (!windowResizeSession) return;
  const dx = event.screenX-windowResizeSession.startX, dy = event.screenY-windowResizeSession.startY;
  let width = windowResizeSession.width, height = windowResizeSession.height;
  if (windowResizeSession.edges.includes('left')) width -= dx; else if (windowResizeSession.edges.includes('right')) width += dx;
  if (windowResizeSession.edges.includes('top')) height -= dy; else if (windowResizeSession.edges.includes('bottom')) height += dy;
  windowResizeLatest = {width,height}; flushWindowResize();
});
function finishWindowResize(event) {
  if (windowResizeCandidate?.pointerId !== event.pointerId) return;
  windowResizeCandidate = null; windowResizeSession = null; windowResizeLatest = null;
}
document.addEventListener('pointerup', finishWindowResize);
document.addEventListener('pointercancel', finishWindowResize);
function flushWindowMove() {
  if (!windowDragOffset || !windowDragLatest || windowMovePending) return;
  const point = windowDragLatest; windowDragLatest = null; windowMovePending = true;
  window.pywebview.api.move_window(point.x - windowDragOffset.offset_x, point.y - windowDragOffset.offset_y)
    .finally(() => { windowMovePending = false; if (windowDragLatest) flushWindowMove(); });
}
windowDragHandle.addEventListener('pointerdown', event => {
  if (event.button !== 0 || event.clientY < 12 || !window.pywebview?.api) return;
  event.preventDefault(); windowDragHandle.setPointerCapture(event.pointerId);
  windowDragCandidate = {pointerId:event.pointerId, screenX:event.screenX, screenY:event.screenY, clientX:event.clientX, clientY:event.clientY, started:false};
  windowDragOffset = null; windowDragLatest = null;
});
document.addEventListener('pointermove', event => {
  if (!windowDragCandidate || event.pointerId !== windowDragCandidate.pointerId) return;
  windowDragLatest = {x:event.screenX, y:event.screenY};
  if (!windowDragCandidate.started) {
    if (Math.hypot(event.screenX-windowDragCandidate.screenX, event.screenY-windowDragCandidate.screenY) < 4) return;
    windowDragCandidate.started = true;
    const candidate = windowDragCandidate;
    window.pywebview.api.begin_window_drag(candidate.screenX, candidate.screenY, candidate.clientX, candidate.clientY)
      .then(offset => { if (windowDragCandidate?.pointerId === candidate.pointerId) { windowDragOffset = offset; flushWindowMove(); } })
      .catch(() => { windowDragCandidate = null; });
  } else flushWindowMove();
});
function finishWindowDrag(event) {
  if (windowDragCandidate?.pointerId !== event.pointerId) return;
  windowDragCandidate = null; windowDragOffset = null; windowDragLatest = null;
}
document.addEventListener('pointerup', finishWindowDrag);
document.addEventListener('pointercancel', finishWindowDrag);
windowDragHandle.addEventListener('dblclick', event => { event.preventDefault(); windowAction('toggle_maximize'); });

function windowAction(action) {
  if (window.pywebview?.api?.[action]) window.pywebview.api[action]();
  else toast('请通过 start.bat 在 Windows 桌面窗口中运行');
}


const themeTrigger = $('#theme-trigger');
const themeMenu = $('#theme-menu');
const themeChoices = $$('[data-theme-choice]', themeMenu);
const systemTheme = window.matchMedia('(prefers-color-scheme: dark)');
let themePreference = localStorage.getItem('plana-theme') || 'system';
function applyTheme(preference = themePreference) {
  themePreference = preference;
  const dark = preference === 'dark' || (preference === 'system' && systemTheme.matches);
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
  themeChoices.forEach(choice => choice.setAttribute('aria-checked', String(choice.dataset.themeChoice === preference)));
  const label = preference === 'system' ? '跟随系统' : preference === 'dark' ? '深色' : '浅色';
  themeTrigger.title = `主题：${label}`;
  themeTrigger.setAttribute('aria-label', `主题：${label}`);
}
function closeThemeMenu() {
  themeMenu.hidden = true;
  themeTrigger.setAttribute('aria-expanded', 'false');
}
themeTrigger.addEventListener('click', event => {
  event.stopPropagation();
  themeMenu.hidden = !themeMenu.hidden;
  themeTrigger.setAttribute('aria-expanded', String(!themeMenu.hidden));
});
themeChoices.forEach(choice => choice.addEventListener('click', () => {
  localStorage.setItem('plana-theme', choice.dataset.themeChoice);
  applyTheme(choice.dataset.themeChoice);
  closeThemeMenu();
}));
document.addEventListener('click', event => {
  if (!themeMenu.hidden && !event.target.closest('.theme-control')) closeThemeMenu();
});
document.addEventListener('keydown', event => { if (event.key === 'Escape') closeThemeMenu(); });
systemTheme.addEventListener?.('change', () => { if (themePreference === 'system') applyTheme(); });
applyTheme();

render();
