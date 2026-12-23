// ==UserScript==
// @name         自选元素自动点击
// @namespace    https://github.com/masakacj/QLScriptPublic
// @version      1.0.3
// @description  点击网页右下角「自动点击」来点选元素，或填写 CSS 与文字。按站点管理规则。
// @match        https://*/*
// @match        http://*/*
// @noframes
// @run-at       document-idle
// @grant        GM_registerMenuCommand
// @grant        GM_getValue
// @grant        GM_setValue
// @grant        GM_addValueChangeListener
// @updateURL    https://raw.githubusercontent.com/masakacj/QLScriptPublic/main/userscripts/AutoClick.user.js
// @downloadURL  https://raw.githubusercontent.com/masakacj/QLScriptPublic/main/userscripts/AutoClick.user.js
// ==/UserScript==
(() => {
  'use strict';
  const key = 'click:' + location.origin;
  let state = GM_getValue(key, {on:true, rules:[]});
  const history = new Map();
  let timer, panel, launcher, picking = false;
  const normalize = s => s.trim().replace(/\s+/g, ' ');
  const label = el => normalize(el.matches('input[type=button],input[type=submit]') ?
    el.value : el.textContent || '') || normalize(el.getAttribute('aria-label') || '');
  function targets(rule) {
    return Array.from(document.querySelectorAll(rule.css)).filter(el =>
      typeof el.click === 'function' && (!rule.text || label(el) === rule.text) &&
      !el.closest('[hidden],[inert],[aria-hidden=true]') &&
      el.getClientRects().length && el.getBoundingClientRect().width > 0 &&
      el.getBoundingClientRect().height > 0 && getComputedStyle(el).visibility === 'visible' &&
      (!el.checkVisibility || el.checkVisibility({opacityProperty:true})));
  }
  function ready(el) {
    return !el.closest(':disabled,[disabled],[aria-disabled=true],[aria-busy=true]') &&
      getComputedStyle(el).pointerEvents !== 'none';
  }
  function tick() {
    if (panel || picking || document.hidden || !state.on) return;
    for (const r of state.rules) {
      if (!r.on || (r.path && r.path !== location.pathname)) continue;
      const prev = history.get(r);
      if (prev && (r.mode === 'once' || Date.now()-prev.at < r.seconds*1000)) continue;
      const found = targets(r);
      if (found.length !== 1 || !ready(found[0])) continue;
      const el = found[0];
      if (r.mode === 'new' && prev?.seen.has(el)) continue;
      const seen = prev?.seen || new WeakSet();
      seen.add(el);
      history.set(r, {seen, at:Date.now()});
      el.click();
      break;
    }
  }
  function schedule() {
    clearInterval(timer);
    if (state.on && state.rules.some(r => r.on)) timer = setInterval(tick, 500);
  }
  function save() {
    GM_setValue(key, state);
    schedule();
  }
  function selector(el) {
    const parts = [];
    for (let n=el; n; n=n.parentElement) {
      const tag = CSS.escape(n.localName);
      for (const attr of ['id','data-testid','data-action','name','aria-label']) {
        const value = n.getAttribute(attr);
        if (!value) continue;
        const candidate = tag+'['+attr+'="'+CSS.escape(value)+'"]';
        if (document.querySelectorAll(candidate).length === 1) return [candidate,...parts].join(' > ');
      }
      const siblings = Array.from(n.parentElement?.children || [n]).filter(s=>s.localName===n.localName);
      parts.unshift(tag+(siblings.length>1 ? ':nth-of-type('+(siblings.indexOf(n)+1)+')' : ''));
    }
    return parts.join(' > ');
  }
  function close() {
    panel?.remove();
    panel = null;
    updateLauncher();
  }
  function updateLauncher() {
    if (launcher) launcher.style.setProperty('display', panel || picking ? 'none' : 'block', 'important');
  }
  // Build the interface with DOM nodes so it works under Trusted Types.
  function makeElement(tag, attributes, ...children) {
    const element = document.createElement(tag);
    for (const [name, value] of Object.entries(attributes)) element.setAttribute(name, value);
    element.append(...children);
    return element;
  }
  function mountLauncher() {
    launcher = document.createElement('div');
    launcher.style.cssText = 'all:initial!important;position:fixed!important;right:16px!important;bottom:20px!important;z-index:2147483647!important';
    const root = launcher.attachShadow({mode:'closed'});
    root.append(
      makeElement("style", {},
        "\n      button{font:14px/1.4 system-ui;color:white;background:#006e66;border:1px solid #fff8;\n        border-radius:24px;padding:10px 16px;cursor:pointer;box-shadow:0 3px 14px #0003}\n      button:hover{background:#00534d}button:focus-visible{outline:3px solid #36c5d6;outline-offset:3px}\n    "),
      makeElement("button", {"type": "button", "title": "自选元素自动点击 v1.0.3 · Alt+Shift+A"},
        "自动点击")
    );
    root.querySelector('button').onclick = event => {
      event.stopPropagation();
      open();
    };
    document.documentElement.append(launcher);
    updateLauncher();
  }
  function pick() {
    if (picking) return;
    close();
    picking = true;
    updateLauncher();
    const box = document.createElement('div');
    box.style.cssText='position:fixed;pointer-events:none;z-index:2147483647;outline:3px solid #0ac;background:#00aacc22';
    document.body.append(box);
    const controller = new AbortController();
    const listen = (type,fn) => window.addEventListener(type,fn,{capture:true,signal:controller.signal});
    const target = e => e.target.closest('button,a,input,select,label,[role=button],[role=link],[onclick]') || e.target;
    function stop() {
      controller.abort();
      box.remove();
      picking=false;
      updateLauncher();
    }
    listen('keydown',e=>{if(e.key==='Escape'){e.preventDefault();stop();}});
    listen('pointermove',e=>{
      const b=target(e).getBoundingClientRect();
      Object.assign(box.style,{left:b.x+'px',top:b.y+'px',width:b.width+'px',height:b.height+'px'});
    });
    for (const type of ['pointerdown','mousedown','pointerup','mouseup','click']) {
      listen(type,e=>{
        e.preventDefault();
        e.stopImmediatePropagation();
        if (type!=='click') return;
        const el=target(e);
        stop();
        open({css:selector(el),text:label(el)});
      });
    }
  }
  function open(draft={}, editing=null) {
    if (picking) return;
    close();
    panel=document.createElement('div');
    updateLauncher();
    const root=panel.attachShadow({mode:'closed'});
    root.append(
      makeElement("style", {},
        "\n        dialog{width:min(400px,82vw);border:none;border-radius:16px;padding:22px;color:#172a38;background:white;\n          font:14px/1.6 system-ui;box-shadow:0 16px 64px #10233344;max-height:80vh;overflow:auto}\n        dialog::backdrop{background:#11283a55}\n        header,footer,section{display:flex;align-items:center;gap:8px;margin:10px 0}\n        strong,span{flex:1;overflow-wrap:anywhere}strong{font-size:18px}\n        button,select,input{font:inherit;border:1px solid #ccd8de;background:white;color:inherit;border-radius:8px;padding:6px 9px}\n        input,select{width:100%;box-sizing:border-box;margin:3px 0 9px}\n        button{cursor:pointer;white-space:nowrap}button:hover{background:#eff7fa}\n        #save,#pick{background:#006e66;color:white;border-color:#006e66}\n        small,output{display:block;color:#526777}output{color:#006e66}\n        article{border-top:1px solid #ddd;margin-top:16px}section button{padding:4px 6px}\n      "),
      makeElement("dialog", {},
        makeElement("header", {},
          makeElement("strong", {},
            "自动点击 v1.0.3"),
          makeElement("button", {"id": "toggle"}),
          makeElement("button", {"id": "close"},
            "关闭")),
        makeElement("small", {"id": "site"}),
        makeElement("footer", {},
          makeElement("button", {"id": "pick"},
            "点选网页元素"),
          "按 Esc 取消点选"),
        makeElement("label", {},
          "CSS 选择器",
          makeElement("input", {"id": "css", "placeholder": "例如 button.load-more"})),
        makeElement("label", {},
          "完整文字（可留空）",
          makeElement("input", {"id": "text", "placeholder": "例如 加载更多"})),
        makeElement("label", {},
          "生效范围",
          makeElement("select", {"id": "scope"},
            makeElement("option", {"value": "path"},
              "当前路径（忽略查询参数和锚点）"),
            makeElement("option", {"value": "all"},
              "整个站点"))),
        makeElement("label", {},
          "点击方式",
          makeElement("select", {"id": "mode"},
            makeElement("option", {"value": "once"},
              "每次加载页面只点一次"),
            makeElement("option", {"value": "new"},
              "每个新出现的元素点一次"),
            makeElement("option", {"value": "repeat"},
              "按间隔重复点击"))),
        makeElement("label", {"id": "delay"},
          "最短间隔（秒）",
          makeElement("input", {"id": "seconds", "type": "number", "min": "1", "value": "3"})),
        makeElement("output", {}),
        makeElement("footer", {},
          makeElement("button", {"id": "test"},
            "检查匹配"),
          makeElement("button", {"id": "save"},
            "保存并启用")),
        makeElement("small", {},
          "关闭面板后按你保存的规则运行。仅点击唯一可见且可用的目标。"),
        makeElement("article", {},
          "本站规则"))
    );
    document.body.append(panel);
    const $=s=>root.querySelector(s);
    const message=s=>$('output').textContent=s;
    $('#site').textContent=location.host+location.pathname;
    $('#close').onclick=close;
    $('dialog').oncancel=close;
    $('#pick').onclick=pick;
    $('#toggle').textContent=state.on?'暂停本站':'恢复本站';
    $('#toggle').onclick=()=>{state.on=!state.on;save();close();};
    for(const field of ['css','text','mode','seconds']) if(draft[field]!=null) $('#'+field).value=draft[field];
    $('#scope').value=draft.path===''?'all':'path';
    if(editing && draft.path) $('#scope').options[0].textContent='指定路径 '+draft.path;
    $('#mode').onchange=()=>$('#delay').hidden=$('#mode').value==='once';
    $('#mode').onchange();
    function check(commit) {
      const r={css:$('#css').value.trim(),text:normalize($('#text').value),on:true,
        path:$('#scope').value==='all'?'':draft.path || location.pathname,
        mode:$('#mode').value,seconds:Number($('#seconds').value)};
      if(r.mode==='once') r.seconds=3;
      if(!Number.isFinite(r.seconds)||r.seconds<1) return message('间隔至少为 1 秒');
      let matches;
      try {matches=targets(r);}catch{return message('请填写有效的 CSS 选择器');}
      if(matches.length>1) return message('匹配到 '+matches.length+' 个可见元素，请缩小范围');
      message(!matches.length?'暂未出现，可保存等待':ready(matches[0])?'匹配到 1 个可点击元素':'目标当前不可点击');
      if(!commit) return;
      if(state.rules.some(x=>x!==editing && x.css===r.css && x.text===r.text && x.path===r.path)) return message('规则已存在，请编辑原规则');
      if(editing) state.rules[state.rules.indexOf(editing)]=r;
      else state.rules.push(r);
      state.on=true;
      save();
      close();
    }
    $('#test').onclick=()=>check(false);
    $('#save').onclick=()=>check(true);
    for(const r of state.rules) {
      const row=document.createElement('section');
      const desc=document.createElement('span');
      desc.textContent=(r.text||r.css)+' · '+(r.path||'全站');
      row.append(desc);
      function action(title,fn) {
        const b=document.createElement('button');
        b.textContent=title;
        b.onclick=fn;
        row.append(b);
      }
      action(r.on?'停用':'启用',()=>{r.on=!r.on;history.delete(r);save();open();});
      action('编辑',()=>open(r,r));
      action('删除',()=>{state.rules.splice(state.rules.indexOf(r),1);history.delete(r);save();open();});
      $('article').append(row);
    }
    $('dialog').showModal();
    if(draft.css) check(false);
  }
  mountLauncher();
  window.addEventListener('keydown', event => {
    if (event.altKey && event.shiftKey && event.code === 'KeyA' && !event.ctrlKey && !event.metaKey) {
      event.preventDefault();
      if (panel) close();
      else open();
    }
  });
  if (typeof GM_registerMenuCommand === 'function') {
    for (const [title, callback] of [
      ['点选自动点击目标（Esc 取消）', pick],
      ['管理本站规则 / 手动添加', () => open()]
    ]) {
      try { GM_registerMenuCommand(title, callback); }
      catch (error) { console.warn('[自选元素自动点击] 菜单注册失败，可使用页面右下角按钮', error); }
    }
  }
  if (typeof GM_addValueChangeListener === 'function') try {
    GM_addValueChangeListener(key, (_, old, next, remote) => {
    if (!remote || !next) return;
    for (const rule of next.rules) {
      const oldRule = state.rules.find(x => JSON.stringify(x) === JSON.stringify(rule));
      if (history.has(oldRule)) history.set(rule, history.get(oldRule));
    }
    for (const rule of state.rules) history.delete(rule);
    state = next;
    close();
    schedule();
    });
  } catch (error) {
    console.warn('[自选元素自动点击] 跨标签同步未启用', error);
  }
  schedule();
})();


