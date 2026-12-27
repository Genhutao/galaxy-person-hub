/* dsh-galaxy-person Client entry (DSH Web).
 *
 * Registers a `sidebar.panellist` icon ("Galaxy 人格") and the matching `main`
 * keyed page. React comes from the host module table via require('react'); this
 * file has no imports/exports and no dependency on Harness Client packages.
 * All network reads/writes go to the local Galaxy Person Hub, preferring the
 * Host proxy `/api/galaxy/*` and falling back to `http://127.0.0.1:18083`.
 */
window.__ModuleLoader__.load({
  id: 'dsh-galaxy-person',
  factory(require) {
    const React = require('react')
    const h = React.createElement
    const { useCallback, useEffect, useMemo, useRef, useState } = React

    const PROXY_ROOT = '/api/galaxy'
    const DIRECT_BASE = 'http://127.0.0.1:18083'
    const POLL_MS = 3000
    const REQUEST_TIMEOUT_MS = 12000
    const CHAT_TIMEOUT_MS = 150000
    const API_KEY_STORAGE = 'galaxy-person.api-key'
    const PANEL_LABEL = 'Galaxy 人格'
    const PERSONA_GROUPS = ['core', 'temperament', 'attachment', 'defense', 'social', 'cognitive', 'expression', 'drives', 'plasticity']
    const PERSONA_FIELDS = {
      core: ['identity', 'values', 'boundaries'],
      temperament: ['mood', 'arousal', 'threat_sensitivity', 'novelty_seeking', 'impulse_control', 'recovery_speed'],
      attachment: ['style', 'closeness_need', 'abandonment_sensitivity', 'trust_default'],
      defense: ['preferred', 'thresholds', 'rigidity', 'available'],
      social: ['warmth', 'dominance', 'conformity', 'shame', 'guilt'],
      cognitive: ['abstraction', 'rumination', 'ambiguity_tolerance', 'source_confidence'],
      expression: ['directness', 'verbosity', 'humor', 'warmth', 'profanity'],
      drives: ['sex', 'touch', 'aggression', 'care', 'play', 'rest', 'exploration', 'dominance', 'curiosity'],
      plasticity: ['core', 'temperament', 'expression'],
    }
    const PERSONA_FIELD_HINTS = {
      'core.identity': '字符串，如 Galaxy v0.1',
      'core.values': '字符串数组：每行一项，或用逗号/分号分隔',
      'core.boundaries': '字符串数组：每行一项，或用逗号/分号分隔',
      'attachment.style': 'secure / avoidant / anxious / disorganized / mixed',
      'defense.preferred': '字符串数组，如 reaction_formation, rationalization',
      'defense.thresholds': 'JSON 对象，如 {"rationalization": 0.7}',
      'defense.available': '字符串数组（只读集合，由后端重置）',
    }
    const WORLD_INTENTS = ['look', 'take', 'put', 'move', 'use', 'cook', 'clean', 'read', 'rest', 'phone_look', 'phone_reply']
    const WORKER_KINDS = ['l4', 'extract_memory', 'validate', 'consolidate', 'summarize_actions', 'sensitive']
    const EVENT_CATEGORIES = ['conversation', 'persona', 'memory', 'world', 'actions', 'outbox', 'local', 'feedback', 'system']
    const DEFAULT_EVENT_FILTERS = { category: '', topic: '', q: '', thread: '', limit: 100 }

    const TABS = [
      { id: 'overview', label: '总览', group: '概览', desc: '人格、运行模式、最近活动与快捷入口' },
      { id: 'phoneapps', label: '手机 App', group: '概览', desc: '模拟手机、QQ/B站/浏览器屏幕与 OneBot、登录和更新管理' },
      { id: 'maint', label: '维护总览', group: '维护层', desc: 'L4 灵魂核心与审批、留言板、当日层/日切、精神与视野' },
      { id: 'models', label: '模型与 Agent', group: '维护层', desc: '从当前模型列表为主 AI 与维护层各 agent 指定模型，查看运行与经验' },
      { id: 'knowledge', label: '知识库', group: '记忆与线索', desc: '知识卡、线索关系与 cue+语义混合检索（知识卡不会进入 L4）' },
      { id: 'memory', label: '记忆', group: '记忆与线索', desc: '记忆的写入、检索、更正、遗忘与巩固' },
      { id: 'cues', label: '线索', group: '记忆与线索', desc: '事件与记忆线索索引；仅作检索候选，不是事实' },
      { id: 'selfcore', label: '自我核心', group: '人格与对话', desc: '忆 · 脑 · 觉 · 识 · 我五枢投影、时间河与世界模型' },
      { id: 'chat', label: '对话', group: '人格与对话', desc: '与 Galaxy 对话，查看回复、动作、记忆与提示词回执' },
      { id: 'persona', label: '人格', group: '人格与对话', desc: '9 组人格槽位、提案、长期角色与回滚' },
      { id: 'world', label: '世界', group: '运行与审计', desc: '轻量物理场景、周围环境与可执行世界动作' },
      { id: 'actions', label: '动作', group: '运行与审计', desc: '动作账本与自我状态：做了什么、失败与未完成' },
      { id: 'events', label: '事件', group: '运行与审计', desc: '事件日志是事实源；按分类/线索筛选与详情' },
      { id: 'outbox', label: 'Outbox', group: '运行与审计', desc: '统一出口：入队、投递回执与失败记录' },
      { id: 'worker', label: '本地 Worker', group: '运行与审计', desc: '本地认知任务：L4、抽取、校验、巩固与敏感检测' },
    ]

    const GLYPHS = {
      overview: 'M2.5 8 8 3l5.5 5M4.2 7.2V13h7.6V7.2',
      phoneapps: 'M5 1.8h6a1.2 1.2 0 0 1 1.2 1.2v10A1.2 1.2 0 0 1 11 14.2H5a1.2 1.2 0 0 1-1.2-1.2V3A1.2 1.2 0 0 1 5 1.8ZM7 12.4h2',
      selfcore: 'M8 2.4 13.6 8 8 13.6 2.4 8zM8 5.1v5.8M5.1 8h5.8',
      chat: 'M3 3.5h10v7H7.2L4.5 13v-2.5H3z',
      persona: 'M8 7.6a2.3 2.3 0 1 0 0-4.6 2.3 2.3 0 0 0 0 4.6ZM3.7 13c.4-2.2 2-3.5 4.3-3.5s3.9 1.3 4.3 3.5',
      events: 'M4 4h8M4 8h8M4 12h5',
      cues: 'M2.8 8.6V3.3h5.3l5.1 5.1-4.8 4.8zM5.4 5.6h.01',
      world: 'M8 2.8 13.2 5.6v5L8 13.4 2.8 10.6v-5zM2.8 5.6 8 8.3l5.2-2.7M8 8.3v5.1',
      actions: 'M3 8.4 6.2 11.4 13 4.8',
      memory: 'M4 3h6.4L12.8 5.4V13H4zM6 7h4M6 9.6h4',
      outbox: 'M2.8 8.8 13 3.4l-4 9.4-1.8-3.7zM7.2 9.1 13 3.4',
      worker: 'M5.4 5.4h5.2v5.2H5.4zM8 2.4v3M8 10.6v3M2.4 8h3M10.6 8h3',
      maint: 'M8 2.4v2.4M8 11.2v2.4M2.4 8h2.4M11.2 8h2.4M8 5.4a2.6 2.6 0 1 0 0 5.2 2.6 2.6 0 0 0 0-5.2Z',
      models: 'M3 3.5h10v3.5H3zM3 9h10v3.5H3zM5 5.2h.01M5 10.8h.01',
      knowledge: 'M3.5 3h5.5l3 3v7h-8.5zM8.5 3v3.5H12M5.5 8.5h5M5.5 10.5h4',
    }

    const CSS = `
.galaxy-person{--gp-card-bg:var(--dsw-alias-bg-layer-1);--gp-soft-bg:var(--dsw-alias-bg-layer-2);flex:1;min-width:0;min-height:0;height:100%;display:flex;flex-direction:column;overflow:hidden;color:var(--dsw-alias-label-primary);background:var(--dsw-alias-bg-base);font-size:13px;line-height:1.5}
.galaxy-person *{box-sizing:border-box}
.galaxy-person h1,.galaxy-person h2,.galaxy-person h3,.galaxy-person p,.galaxy-person dl,.galaxy-person dd,.galaxy-person ol,.galaxy-person ul{margin:0}
.galaxy-person h1{font-size:17px;line-height:1.3;font-weight:650}
.galaxy-person h2{font-size:14px;line-height:1.4;font-weight:650}
.galaxy-person h3{font-size:13px;line-height:1.4;font-weight:600}
.galaxy-person button,.galaxy-person input,.galaxy-person select,.galaxy-person textarea{font:inherit;color:inherit}
.galaxy-person button{background:var(--dsw-alias-bg-layer-1);border:1px solid var(--dsw-alias-border-l2);border-radius:8px;padding:5px 10px;min-height:30px;cursor:pointer;white-space:nowrap}
.galaxy-person button:hover:enabled{background:var(--dsw-alias-interactive-bg-hover)}
.galaxy-person button:disabled{opacity:.55;cursor:not-allowed}
.galaxy-person button.primary{background:var(--dsw-alias-state-business-primary);border-color:transparent;color:var(--dsw-alias-label-on-accent);font-weight:600}
.galaxy-person button.primary:hover:enabled{background:var(--dsw-alias-state-business-primary);filter:brightness(1.08)}
.galaxy-person button.danger{color:var(--dsw-alias-state-error-primary);border-color:var(--dsw-alias-state-error-primary)}
.galaxy-person button.ghost{background:transparent}
.galaxy-person button.sm{min-height:26px;padding:2px 8px;font-size:12px;border-radius:7px}
.galaxy-person button.link{border:0;background:transparent;padding:0;min-height:0;color:var(--dsw-alias-state-business-primary);text-decoration:underline;white-space:normal}
.galaxy-person input,.galaxy-person select,.galaxy-person textarea{background:var(--dsw-alias-bg-base);border:1px solid var(--dsw-alias-border-l2);border-radius:7px;padding:5px 8px;min-width:0}
.galaxy-person input:focus-visible,.galaxy-person select:focus-visible,.galaxy-person textarea:focus-visible,.galaxy-person button:focus-visible{outline:2px solid var(--dsw-alias-state-business-primary);outline-offset:1px}
.galaxy-person textarea{resize:vertical;min-height:60px;width:100%}
.galaxy-person select{max-width:100%}
.galaxy-person .gp-top{display:flex;align-items:center;gap:10px;flex-wrap:wrap;padding:11px 16px;border-bottom:1px solid var(--dsw-alias-border-l2);background:var(--dsw-alias-bg-layer-1)}
.galaxy-person .gp-title{display:flex;align-items:baseline;gap:8px;flex-wrap:wrap;min-width:0}
.galaxy-person .gp-sub{font-size:12px;color:var(--dsw-alias-label-secondary)}
.galaxy-person .gp-topmeta{display:flex;align-items:center;gap:7px;flex-wrap:wrap;margin-inline-start:auto}
.galaxy-person .gp-pill{display:inline-flex;align-items:center;gap:6px;padding:2px 9px;border-radius:999px;border:1px solid var(--dsw-alias-border-l2);font-size:12px;color:var(--dsw-alias-label-secondary);background:var(--dsw-alias-bg-base);white-space:nowrap}
.galaxy-person .gp-dot{width:7px;height:7px;border-radius:50%;background:currentColor;flex:none}
.galaxy-person .gp-pill.is-online{color:var(--dsw-alias-state-success-primary)}
.galaxy-person .gp-pill.is-offline{color:var(--dsw-alias-state-error-primary)}
.galaxy-person .gp-pill.is-checking{color:var(--dsw-alias-state-warning-primary)}
.galaxy-person .gp-badge{display:inline-flex;align-items:center;gap:4px;padding:1px 7px;border-radius:999px;border:1px solid var(--dsw-alias-border-l2);font-size:11px;color:var(--dsw-alias-label-secondary);background:var(--dsw-alias-bg-base);white-space:nowrap;max-width:100%;overflow-wrap:anywhere}
.galaxy-person .gp-badge.ok{color:var(--dsw-alias-state-success-primary)}
.galaxy-person .gp-badge.err{color:var(--dsw-alias-state-error-primary)}
.galaxy-person .gp-badge.warn{color:var(--dsw-alias-state-warning-primary)}
.galaxy-person .gp-badge.info{color:var(--dsw-alias-state-business-primary)}
.galaxy-person .gp-shell{flex:1;min-height:0;display:grid;grid-template-columns:150px minmax(0,1fr)}
.galaxy-person .gp-nav{border-right:1px solid var(--dsw-alias-border-l2);background:var(--dsw-alias-bg-layer-1);padding:10px 8px;display:flex;flex-direction:column;gap:2px;overflow:auto;min-height:0}
.galaxy-person .gp-navbtn{display:flex;align-items:center;gap:8px;width:100%;padding:7px 9px;border:0;border-radius:8px;background:transparent;color:var(--dsw-alias-label-secondary);text-align:left;justify-content:flex-start}
.galaxy-person .gp-navbtn:hover{background:var(--dsw-alias-interactive-bg-hover);color:var(--dsw-alias-label-primary)}
.galaxy-person .gp-navbtn.active{background:var(--dsw-alias-bg-layer-3);color:var(--dsw-alias-label-primary);font-weight:600}
.galaxy-person .gp-navbtn svg{flex:none}
.galaxy-person .gp-navfoot{margin-top:auto;padding:9px 6px 2px;border-top:1px solid var(--dsw-alias-border-l1);font-size:11px;color:var(--dsw-alias-label-tertiary);display:flex;flex-direction:column;gap:3px;overflow-wrap:anywhere}
.galaxy-person .gp-main{min-width:0;min-height:0;overflow:auto;padding:14px 16px 28px;display:flex;flex-direction:column;gap:12px}
.galaxy-person .gp-tab{display:flex;flex-direction:column;gap:12px;min-width:0}
.galaxy-person .gp-card{border:1px solid var(--dsw-alias-border-l2);border-radius:10px;background:var(--gp-card-bg);padding:12px;min-width:0;display:flex;flex-direction:column;gap:9px}
.galaxy-person .gp-card.tight{padding:10px}
.galaxy-person .gp-grid{display:grid;gap:10px;grid-template-columns:repeat(auto-fit,minmax(min(100%,230px),1fr));align-items:start}
.galaxy-person .gp-grid.wide{grid-template-columns:repeat(auto-fit,minmax(min(100%,300px),1fr))}
.galaxy-person .gp-row{display:flex;align-items:center;gap:8px;flex-wrap:wrap;min-width:0}
.galaxy-person .gp-row.end{justify-content:flex-end}
.galaxy-person .gp-row.between{justify-content:space-between}
.galaxy-person .gp-col{display:flex;flex-direction:column;gap:8px;min-width:0}
.galaxy-person .gp-muted{color:var(--dsw-alias-label-secondary);font-size:12px;overflow-wrap:anywhere}
.galaxy-person .gp-faint{color:var(--dsw-alias-label-tertiary);font-size:11px;overflow-wrap:anywhere}
.galaxy-person .gp-mono{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,"Liberation Mono",monospace;font-size:12px;overflow-wrap:anywhere}
.galaxy-person .gp-err{color:var(--dsw-alias-state-error-primary)}
.galaxy-person .gp-ok{color:var(--dsw-alias-state-success-primary)}
.galaxy-person .gp-warn{color:var(--dsw-alias-state-warning-primary)}
.galaxy-person .gp-accent{color:var(--dsw-alias-state-business-primary)}
.galaxy-person .gp-banner{display:flex;align-items:center;gap:8px;flex-wrap:wrap;padding:8px 10px;border:1px solid var(--dsw-alias-border-l2);border-radius:8px;background:var(--gp-soft-bg);font-size:12px;overflow-wrap:anywhere}
.galaxy-person .gp-banner.err{border-color:var(--dsw-alias-state-error-primary);color:var(--dsw-alias-state-error-primary)}
.galaxy-person .gp-banner.ok{border-color:var(--dsw-alias-state-success-primary);color:var(--dsw-alias-state-success-primary)}
.galaxy-person .gp-banner.warn{border-color:var(--dsw-alias-state-warning-primary);color:var(--dsw-alias-state-warning-primary)}
.galaxy-person .gp-banner.info{border-color:var(--dsw-alias-border-l2)}
.galaxy-person .gp-banner .gp-grow{flex:1 1 180px;min-width:0}
.galaxy-person .gp-kv{display:grid;grid-template-columns:max-content minmax(0,1fr);gap:4px 12px;font-size:12px;min-width:0}
.galaxy-person .gp-kv dt{color:var(--dsw-alias-label-secondary);white-space:nowrap}
.galaxy-person .gp-kv dd{min-width:0;overflow-wrap:anywhere}
.galaxy-person .gp-list{list-style:none;margin:0;padding:0;display:flex;flex-direction:column;gap:7px;min-width:0}
.galaxy-person .gp-item{border:1px solid var(--dsw-alias-border-l1);border-radius:8px;padding:8px 10px;background:var(--dsw-alias-bg-base);min-width:0;display:flex;flex-direction:column;gap:5px}
.galaxy-person .gp-item.clickable{cursor:pointer}
.galaxy-person .gp-item.clickable:hover{border-color:var(--dsw-alias-border-l3);background:var(--gp-soft-bg)}
.galaxy-person .gp-item.selected{border-color:var(--dsw-alias-state-business-primary);background:var(--gp-soft-bg)}
.galaxy-person .gp-itemhead{display:flex;align-items:center;gap:7px;flex-wrap:wrap;min-width:0}
.galaxy-person .gp-itemhead .gp-grow{flex:1 1 120px;min-width:0}
.galaxy-person .gp-grow{flex:1 1 120px;min-width:0}
.galaxy-person .gp-pre{margin:0;padding:8px 10px;border-radius:8px;border:1px solid var(--dsw-alias-border-l1);background:var(--gp-soft-bg);font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,"Liberation Mono",monospace;font-size:11.5px;line-height:1.5;white-space:pre-wrap;word-break:break-word;max-height:380px;overflow:auto;color:var(--dsw-alias-label-primary)}
.galaxy-person .gp-pre.tall{max-height:520px}
.galaxy-person .gp-empty{padding:18px 10px;text-align:center;color:var(--dsw-alias-label-secondary);font-size:12px;border:1px dashed var(--dsw-alias-border-l2);border-radius:8px}
.galaxy-person .gp-field{display:flex;flex-direction:column;gap:3px;min-width:0;font-size:12px}
.galaxy-person .gp-field.grow{flex:1 1 160px}
.galaxy-person .gp-fieldlabel{color:var(--dsw-alias-label-secondary);font-size:11.5px}
.galaxy-person .gp-form{display:flex;flex-direction:column;gap:8px;min-width:0}
.galaxy-person .gp-formrow{display:flex;gap:8px;flex-wrap:wrap;align-items:flex-end;min-width:0}
.galaxy-person .gp-check{display:inline-flex;align-items:center;gap:6px;font-size:12px;color:var(--dsw-alias-label-secondary);min-height:28px;cursor:pointer}
.galaxy-person .gp-check input{width:auto;margin:0}
.galaxy-person .gp-details{border:1px solid var(--dsw-alias-border-l1);border-radius:8px;background:var(--dsw-alias-bg-base);padding:6px 9px}
.galaxy-person .gp-details>summary{cursor:pointer;color:var(--dsw-alias-label-secondary);font-size:12px;padding:2px 0;list-style:none;display:flex;align-items:center;gap:6px}
.galaxy-person .gp-details>summary::-webkit-details-marker{display:none}
.galaxy-person .gp-details>summary::before{content:'▸';font-size:10px;color:var(--dsw-alias-label-tertiary)}
.galaxy-person .gp-details[open]>summary::before{content:'▾'}
.galaxy-person .gp-detailsbody{padding-top:7px;display:flex;flex-direction:column;gap:7px}
.galaxy-person .gp-chat{display:grid;grid-template-columns:230px minmax(0,1fr);gap:12px;align-items:start}
.galaxy-person .gp-threads{max-height:60vh;overflow:auto;display:flex;flex-direction:column;gap:6px}
.galaxy-person .gp-thread{border:1px solid var(--dsw-alias-border-l1);border-radius:8px;padding:7px 9px;background:var(--dsw-alias-bg-base);cursor:pointer;min-width:0}
.galaxy-person .gp-thread:hover{border-color:var(--dsw-alias-border-l3);background:var(--gp-soft-bg)}
.galaxy-person .gp-thread.selected{border-color:var(--dsw-alias-state-business-primary);background:var(--gp-soft-bg)}
.galaxy-person .gp-threadtitle{font-size:12.5px;font-weight:600;overflow-wrap:anywhere}
.galaxy-person .gp-chatmain{display:flex;flex-direction:column;gap:10px;min-width:0}
.galaxy-person .gp-messages{display:flex;flex-direction:column;gap:8px;max-height:46vh;overflow:auto;padding-right:2px}
.galaxy-person .gp-msg{border:1px solid var(--dsw-alias-border-l1);border-left-width:3px;border-radius:8px;padding:7px 10px;background:var(--dsw-alias-bg-base);min-width:0}
.galaxy-person .gp-msg.user{border-left-color:var(--dsw-alias-state-business-primary)}
.galaxy-person .gp-msg.assistant{border-left-color:var(--dsw-alias-state-success-primary)}
.galaxy-person .gp-msgtext{white-space:pre-wrap;overflow-wrap:anywhere;font-size:13px}
.galaxy-person .gp-msgmeta{display:flex;gap:7px;flex-wrap:wrap;align-items:center;margin-bottom:3px;font-size:11px;color:var(--dsw-alias-label-tertiary)}
.galaxy-person .gp-composer{display:flex;flex-direction:column;gap:7px;border-top:1px solid var(--dsw-alias-border-l1);padding-top:9px}
.galaxy-person .gp-composer textarea{min-height:68px}
.galaxy-person .gp-split{display:grid;grid-template-columns:minmax(0,340px) minmax(0,1fr);gap:12px;align-items:start}
.galaxy-person .gp-events{max-height:62vh;overflow:auto;display:flex;flex-direction:column;gap:6px}
.galaxy-person .gp-chips{display:flex;gap:6px;flex-wrap:wrap;min-width:0}
.galaxy-person .gp-chip{border:1px solid var(--dsw-alias-border-l2);border-radius:999px;padding:2px 8px;font-size:11.5px;background:var(--dsw-alias-bg-base);color:var(--dsw-alias-label-secondary);cursor:pointer;white-space:nowrap}
.galaxy-person .gp-chip:hover{background:var(--dsw-alias-interactive-bg-hover);color:var(--dsw-alias-label-primary)}
.galaxy-person .gp-chip.static{cursor:default}
.galaxy-person .gp-chip.static:hover{background:var(--dsw-alias-bg-base);color:var(--dsw-alias-label-secondary)}
.galaxy-person .gp-stat{display:flex;flex-direction:column;gap:1px}
.galaxy-person .gp-stat b{font-size:16px;font-weight:650;font-variant-numeric:tabular-nums}
.galaxy-person .gp-stat span{font-size:11px;color:var(--dsw-alias-label-secondary)}
.galaxy-person .gp-stats{display:grid;grid-template-columns:repeat(auto-fit,minmax(74px,1fr));gap:8px 12px}
.galaxy-person .gp-preline{white-space:pre-wrap;overflow-wrap:anywhere}
.galaxy-person .gp-nowrap{white-space:nowrap}
.galaxy-person .gp-motto{font-size:15px;line-height:1.5;font-weight:650;color:var(--dsw-alias-label-primary);overflow-wrap:anywhere}
.galaxy-person .gp-faculties{display:grid;gap:10px;grid-template-columns:repeat(auto-fit,minmax(min(100%,215px),1fr));align-items:start}
.galaxy-person .gp-faculty{border:1px solid var(--dsw-alias-border-l2);border-radius:10px;background:var(--gp-card-bg);padding:11px;min-width:0;display:flex;flex-direction:column;gap:6px}
.galaxy-person .gp-facultyhead{display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.galaxy-person .gp-facultyhead strong{font-size:13.5px}
.galaxy-person .gp-faculty p{font-size:12px;overflow-wrap:anywhere}
.galaxy-person .gp-faculty .gp-list{gap:4px}
.galaxy-person .gp-faculty .gp-item{padding:5px 7px;background:var(--gp-soft-bg)}
.galaxy-person .gp-scroll{max-height:300px;overflow:auto}
@media (max-width:900px){.galaxy-person .gp-chat{grid-template-columns:minmax(0,1fr)}.galaxy-person .gp-split{grid-template-columns:minmax(0,1fr)}.galaxy-person .gp-threads{max-height:200px}}
.galaxy-person .gp-shell{grid-template-columns:212px minmax(0,1fr)}
.galaxy-person .gp-top{padding:12px 20px;gap:12px;background:var(--dsw-alias-bg-layer-1)}
.galaxy-person .gp-top-main{display:flex;flex-direction:column;gap:2px;min-width:0}
.galaxy-person .gp-top-sub{font-size:12px;color:var(--dsw-alias-label-secondary);overflow-wrap:anywhere}
.galaxy-person .gp-nav{padding:10px 10px 14px;gap:0;overflow-y:auto}
.galaxy-person .gp-navgroup{margin:11px 6px 4px;font-size:11px;font-weight:600;letter-spacing:.04em;color:var(--dsw-alias-label-tertiary);user-select:none}
.galaxy-person .gp-navgroup:first-of-type{margin-top:2px}
.galaxy-person .gp-navbtn{padding:7px 10px;font-size:12.5px;gap:9px}
.galaxy-person .gp-navbtn.active{background:var(--dsw-alias-bg-layer-3);box-shadow:inset 2.5px 0 0 var(--dsw-alias-state-business-primary)}
.galaxy-person .gp-navsearch{padding:4px 2px 6px}
.galaxy-person .gp-navsearch input{width:100%;font-size:12px;padding:5px 9px}
.galaxy-person .gp-main{padding:16px 20px 32px;gap:14px}
.galaxy-person .gp-pagehead{display:flex;align-items:flex-start;justify-content:space-between;gap:12px;flex-wrap:wrap;padding:2px 0 4px}
.galaxy-person .gp-pagehead h2{font-size:16px;font-weight:650}
.galaxy-person .gp-subtle{font-size:12px;color:var(--dsw-alias-label-secondary);line-height:1.6}
.galaxy-person .gp-card{padding:14px 16px;border-radius:12px;gap:10px}
.galaxy-person .gp-cardhead{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap}
.galaxy-person .gp-cardtitle{font-size:14px;font-weight:650}
.galaxy-person .gp-table{width:100%;border-collapse:collapse;font-size:12.5px}
.galaxy-person .gp-table th{text-align:left;font-weight:600;color:var(--dsw-alias-label-secondary);padding:7px 8px;border-bottom:1px solid var(--dsw-alias-border-l2);white-space:nowrap;font-size:12px}
.galaxy-person .gp-table td{padding:8px;vertical-align:middle;border-bottom:1px solid var(--dsw-alias-border-l1);overflow-wrap:anywhere}
.galaxy-person .gp-table tr:last-child td{border-bottom:0}
.galaxy-person .gp-agentrow{display:grid;grid-template-columns:minmax(190px,260px) minmax(0,1fr) minmax(155px,195px);gap:12px;align-items:center;padding:7px 12px;border:1px solid var(--dsw-alias-border-l1);border-radius:10px;background:var(--dsw-alias-bg-base)}
.galaxy-person .gp-agentname{font-weight:600;font-size:13px;display:flex;align-items:center;gap:6px;flex-wrap:wrap}
.galaxy-person .gp-agentdesc{font-size:11.5px;color:var(--dsw-alias-label-tertiary);margin-top:2px;line-height:1.5}
.galaxy-person .gp-agentselect{width:100%;font-size:12.5px;padding:6px 8px}
.galaxy-person .gp-cuepill{display:inline-flex;align-items:center;gap:6px;border:1px solid var(--dsw-alias-border-l2);border-radius:999px;padding:5px 11px;background:var(--dsw-alias-bg-base);cursor:pointer;font-size:12.5px}
.galaxy-person .gp-cuepill:hover{border-color:var(--dsw-alias-state-business-primary);background:var(--gp-soft-bg)}
.galaxy-person .gp-cuepill b{font-weight:600}
.galaxy-person .gp-cuepill span{font-size:11px;color:var(--dsw-alias-state-business-primary);background:var(--gp-soft-bg);border-radius:999px;padding:0 6px}
.galaxy-person .gp-cuewall{display:flex;flex-wrap:wrap;gap:8px;align-items:flex-start}
.galaxy-person .gp-meterrow{display:grid;grid-template-columns:repeat(auto-fit,minmax(110px,1fr));gap:8px}
.galaxy-person .gp-meterbox{border:1px solid var(--dsw-alias-border-l1);border-radius:10px;padding:9px 11px;background:var(--dsw-alias-bg-base)}
.galaxy-person .gp-meterbox .k{font-size:11px;color:var(--dsw-alias-label-tertiary)}
.galaxy-person .gp-meterbox .v{font-size:18px;font-weight:650;font-variant-numeric:tabular-nums}
@media (max-width:1100px){.galaxy-person .gp-shell{grid-template-columns:184px minmax(0,1fr)}.galaxy-person .gp-agentrow{grid-template-columns:minmax(0,1fr)}}
@media (max-width:760px){.galaxy-person .gp-shell{grid-template-columns:minmax(0,1fr)}.galaxy-person .gp-nav{flex-direction:row;flex-wrap:nowrap;overflow-x:auto;border-right:0;border-bottom:1px solid var(--dsw-alias-border-l2);padding:6px 8px}.galaxy-person .gp-navgroup,.galaxy-person .gp-navsearch,.galaxy-person .gp-qqside{display:none}.galaxy-person .gp-navbtn{width:auto;white-space:nowrap}.galaxy-person .gp-navfoot{display:none}.galaxy-person .gp-main{padding:10px 12px 24px}}
.galaxy-person .gp-qqside{margin:2px 0 8px;border:1px solid var(--dsw-alias-border-l2);border-radius:10px;background:var(--dsw-alias-bg-base);padding:8px;display:flex;flex-direction:column;gap:6px;flex:none}
.galaxy-person .gp-qqside-head{display:flex;align-items:center;gap:5px;min-width:0;font-size:12px;font-weight:650}
.galaxy-person .gp-qqside-head .gp-grow{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.galaxy-person .gp-qqside-head .gp-badge{flex:none;font-size:10px;padding:0 5px}
.galaxy-person .gp-qqside-body{display:flex;flex-direction:column;gap:6px;max-height:430px;overflow-y:auto;overflow-x:hidden}
.galaxy-person .gp-qrbox{width:150px;max-width:100%;aspect-ratio:1/1;margin:0 auto;border:1px solid var(--dsw-alias-border-l2);border-radius:10px;background:var(--dsw-alias-bg-layer-1);display:flex;flex-direction:column;align-items:center;justify-content:center;padding:7px;text-align:center;overflow:hidden;color:var(--dsw-alias-label-secondary);font-size:11px;gap:4px}
.galaxy-person .gp-clamp2{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
.galaxy-person .gp-clamp1{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.galaxy-person .gp-mini-progress{height:5px;border-radius:999px;background:var(--dsw-alias-bg-layer-2);overflow:hidden}
.galaxy-person .gp-mini-progress>span{display:block;height:100%;background:var(--dsw-alias-state-business-primary);transition:width .2s ease}
.galaxy-person .gp-phone-layout{display:grid;grid-template-columns:380px minmax(0,1fr);gap:16px;align-items:start}
.galaxy-person .gp-phone-col{display:flex;flex-direction:column;gap:12px;min-width:0}
.galaxy-person .gp-phone-shell{width:380px;max-width:100%;margin:0 auto;border:9px solid var(--dsw-alias-border-l3);border-radius:38px;background:var(--dsw-alias-bg-layer-1);box-shadow:0 10px 28px rgba(0,0,0,0.16);overflow:hidden;position:relative}
.galaxy-person .gp-phone-notch{width:92px;height:6px;border-radius:999px;background:var(--dsw-alias-border-l3);margin:9px auto 4px}
.galaxy-person .gp-phone-status{display:flex;align-items:center;justify-content:space-between;padding:3px 15px 7px;font-size:11.5px;font-weight:600;color:var(--dsw-alias-label-primary)}
.galaxy-person .gp-phone-screen{position:relative;height:590px;max-height:62vh;min-height:440px;overflow-y:auto;background:var(--dsw-alias-bg-base);border-top:1px solid var(--dsw-alias-border-l1);border-bottom:1px solid var(--dsw-alias-border-l1);display:flex;flex-direction:column}
.galaxy-person .gp-phone-homebar{width:108px;height:4px;border-radius:999px;background:var(--dsw-alias-border-l3);margin:7px auto}
.galaxy-person .gp-phone-bar{display:flex;align-items:center;gap:8px;padding:9px 11px;border-bottom:1px solid var(--dsw-alias-border-l2);background:var(--dsw-alias-bg-layer-1);position:sticky;top:0;z-index:2}
.galaxy-person .gp-appgrid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:22px 16px;padding:32px 26px 18px}
.galaxy-person .gp-appicon{position:relative;border:0;background:transparent;padding:4px;display:flex;flex-direction:column;align-items:center;gap:7px;min-height:0;white-space:normal}
.galaxy-person .gp-appicon:hover:enabled{background:transparent;transform:translateY(-1px)}
.galaxy-person .gp-appiconbox{width:62px;height:62px;border-radius:16px;background:var(--dsw-alias-state-business-primary);color:var(--dsw-alias-label-on-accent);display:flex;align-items:center;justify-content:center;font-size:21px;font-weight:700;box-shadow:0 4px 10px rgba(0,0,0,0.14);position:relative}
.galaxy-person .gp-appbadges{position:absolute;top:-6px;right:-10px;display:flex;flex-direction:column;align-items:flex-end;gap:2px;z-index:2}
.galaxy-person .gp-reddot{min-width:19px;height:19px;padding:0 5px;border-radius:999px;background:var(--dsw-alias-state-error-primary);color:var(--dsw-alias-label-on-accent);font-size:10px;line-height:19px;font-weight:700;text-align:center;box-shadow:0 0 0 2px var(--dsw-alias-bg-base)}
.galaxy-person .gp-atpill{display:inline-flex;align-items:center;padding:0 5px;border-radius:999px;background:var(--dsw-alias-state-error-primary);color:var(--dsw-alias-label-on-accent);font-size:10px;line-height:16px;font-weight:700}
.galaxy-person .gp-chatrow{display:flex;align-items:center;gap:9px;padding:10px 11px;border-bottom:1px solid var(--dsw-alias-border-l1);cursor:pointer;background:var(--dsw-alias-bg-base);text-align:left;border-radius:0;border-top:0;border-left:0;border-right:0;white-space:normal}
.galaxy-person .gp-avatar{width:38px;height:38px;border-radius:50%;flex:none;background:var(--dsw-alias-bg-layer-3);color:var(--dsw-alias-state-business-primary);display:flex;align-items:center;justify-content:center;font-weight:650;overflow:hidden}
.galaxy-person .gp-bubbles{padding:10px;display:flex;flex-direction:column;gap:9px;flex:1}
.galaxy-person .gp-bubble-wrap{display:flex;flex-direction:column;gap:3px;max-width:84%}
.galaxy-person .gp-bubble-wrap.self{align-self:flex-end;align-items:flex-end}
.galaxy-person .gp-bubble{padding:7px 10px;border-radius:11px;background:var(--dsw-alias-bg-layer-2);white-space:pre-wrap;overflow-wrap:anywhere;font-size:12.5px}
.galaxy-person .gp-bubble.self{background:var(--dsw-alias-state-business-primary);color:var(--dsw-alias-label-on-accent)}
.galaxy-person .gp-player{position:relative;width:100%;aspect-ratio:16/9;background:var(--dsw-alias-bg-layer-3);overflow:hidden;display:flex;align-items:center;justify-content:center;color:var(--dsw-alias-label-secondary)}
.galaxy-person .gp-player img{width:100%;height:100%;object-fit:cover;display:block}
.galaxy-person .gp-subtitle{position:absolute;left:8px;right:8px;bottom:7px;padding:4px 8px;border-radius:6px;background:rgba(0,0,0,0.65);color:var(--dsw-alias-label-on-accent);font-size:11.5px;text-align:center;line-height:1.35}
.galaxy-person .gp-player-tag{position:absolute;top:7px;padding:2px 7px;border-radius:6px;background:rgba(0,0,0,0.6);color:var(--dsw-alias-label-on-accent);font-size:10.5px}
.galaxy-person .gp-search-item{width:100%;text-align:left;border-radius:0;border-left:0;border-right:0;border-top:0;background:transparent;white-space:normal;padding:10px 11px}
.galaxy-person .gp-rank{width:21px;height:21px;border-radius:50%;background:var(--dsw-alias-bg-layer-2);display:inline-flex;align-items:center;justify-content:center;font-size:11px;flex:none;color:var(--dsw-alias-state-business-primary);font-weight:650}
.galaxy-person .gp-popup{position:absolute;z-index:6;left:12px;right:12px;top:12px;border:1px solid var(--dsw-alias-border-l2);border-radius:12px;background:var(--dsw-alias-bg-layer-1);box-shadow:0 10px 26px rgba(0,0,0,0.22);padding:12px;display:flex;flex-direction:column;gap:8px}
@media (max-width:1100px){.galaxy-person .gp-phone-layout{grid-template-columns:minmax(0,1fr)}}
`

    // -----------------------------------------------------------------------
    // Formatting / parsing helpers
    // -----------------------------------------------------------------------

    const pad2 = (n) => String(n).padStart(2, '0')
    const asArray = (value) => (Array.isArray(value) ? value : [])
    const isObj = (value) => Boolean(value) && typeof value === 'object' && !Array.isArray(value)

    function shortText(value, max = 120) {
      const text = String(value == null ? '' : value).replace(/\s+/g, ' ').trim()
      if (!text) return ''
      const limit = max || 120
      return text.length <= limit ? text : text.slice(0, Math.max(0, limit - 1)) + '…'
    }

    function fmtTime(value) {
      if (!value) return '—'
      const date = new Date(value)
      if (Number.isNaN(date.getTime())) return String(value).slice(0, 19)
      return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())} ${pad2(date.getHours())}:${pad2(date.getMinutes())}:${pad2(date.getSeconds())}`
    }

    function fmtClock(value) {
      if (!value) return '—'
      const date = new Date(value)
      if (Number.isNaN(date.getTime())) return '—'
      return `${pad2(date.getHours())}:${pad2(date.getMinutes())}:${pad2(date.getSeconds())}`
    }

    function jsonText(value) {
      try {
        return JSON.stringify(value, null, 2)
      } catch {
        return String(value)
      }
    }

    function valueText(value, max = 80) {
      if (value === null || value === undefined) return '—'
      if (Array.isArray(value)) return value.map((item) => valueText(item, 36)).join('、')
      if (typeof value === 'object') return shortText(JSON.stringify(value), max)
      return shortText(String(value), max)
    }

    function fmt2(value, digits = 2) {
      if (value === null || value === undefined || value === '') return '—'
      const n = Number(value)
      if (!Number.isFinite(n)) return String(value)
      if (Number.isInteger(n)) return String(n)
      const factor = 10 ** digits
      return String(Math.round(n * factor) / factor)
    }

    function contentToText(content) {
      if (typeof content === 'string') return content
      if (!Array.isArray(content)) return ''
      const parts = []
      for (const block of content) {
        if (typeof block === 'string') {
          if (block.trim()) parts.push(block)
          continue
        }
        if (block && typeof block === 'object' && typeof block.text === 'string') {
          const type = block.type
          if (type === 'text' || type === 'output_text' || type === undefined) parts.push(block.text)
        }
      }
      return parts.join('\n')
    }

    function eventText(event) {
      const payload = isObj(event && event.payload) ? event.payload : {}
      const candidates = [payload.text, payload.speech, payload.reply, payload.content, payload.message && payload.message.content]
      for (const candidate of candidates) {
        if (typeof candidate === 'string' && candidate.trim()) return candidate
        if (Array.isArray(candidate)) {
          const text = contentToText(candidate)
          if (text.trim()) return text
        }
      }
      return ''
    }

    function payloadPreview(event, max = 110) {
      const payload = isObj(event && event.payload) ? event.payload : {}
      const text = eventText(event)
      if (text) return shortText(text, max)
      if (payload.error) return shortText(String(payload.error), max)
      if (payload.summary) return shortText(String(payload.summary), max)
      if (payload.kind) return shortText(`${payload.kind}${payload.worker ? ` / ${payload.worker}` : ''}`, max)
      return shortText(jsonText(payload), max)
    }

    function statusTone(status) {
      const s = String(status || '').toLowerCase()
      if (['executed', 'sent', 'active', 'approved', 'stored', 'ok', 'success', 'completed', 'applied'].includes(s)) return 'ok'
      if (['failed', 'rejected', 'dead', 'error', 'deleted', 'fallen'].includes(s)) return 'err'
      if (['pending', 'proposed', 'new', 'queued', 'simulated', 'stored'].includes(s)) return 'warn'
      if (['roleplay', 'info'].includes(s)) return 'info'
      return ''
    }

    function phoneStatusTone(status) {
      const s = String(status || '').toLowerCase()
      if (s === 'replied') return 'ok'
      if (s === 'delivered') return 'info'
      if (s === 'pending') return 'warn'
      return ''
    }

    function phoneStatusLabel(status) {
      const s = String(status || '').toLowerCase()
      if (s === 'replied') return '已回复'
      if (s === 'delivered') return '已送达待回复'
      if (s === 'pending') return '排队/未读'
      return s || '未知'
    }

    function safeJsonParse(text, fallback) {
      try {
        return JSON.parse(text)
      } catch {
        return fallback
      }
    }

    function readStoredKey() {
      try {
        return window.localStorage ? (window.localStorage.getItem(API_KEY_STORAGE) || '') : ''
      } catch {
        return ''
      }
    }

    function writeStoredKey(value) {
      try {
        if (!window.localStorage) return
        if (value) window.localStorage.setItem(API_KEY_STORAGE, value)
        else window.localStorage.removeItem(API_KEY_STORAGE)
      } catch { /* storage may be unavailable; key stays in memory */ }
    }

    function parsePersonaValue(group, field, raw) {
      const text = String(raw == null ? '' : raw).trim()
      const isArrayField = (group === 'core' && (field === 'values' || field === 'boundaries'))
        || (group === 'defense' && (field === 'preferred' || field === 'available'))
      if (isArrayField) {
        if (text.startsWith('[')) {
          const parsed = safeJsonParse(text, null)
          if (Array.isArray(parsed)) return parsed.map((item) => String(item))
        }
        return text.split(/[\n,，;；]+/).map((item) => item.trim()).filter(Boolean)
      }
      if (group === 'attachment' && field === 'style') return text
      if (group === 'core' && field === 'identity') {
        if (!text) throw new Error('identity 不能为空')
        return text
      }
      if (group === 'defense' && field === 'thresholds') {
        const parsed = safeJsonParse(text || '{}', null)
        if (!isObj(parsed)) throw new Error('thresholds 需为 JSON 对象，如 {"rationalization":0.7}')
        return parsed
      }
      if (group !== 'core') {
        const num = Number(text)
        if (text !== '' && Number.isFinite(num)) return num
      }
      if (text.startsWith('[') || text.startsWith('{')) {
        const parsed = safeJsonParse(text, null)
        if (parsed !== null) return parsed
      }
      return text
    }

    // -----------------------------------------------------------------------
    // API layer: proxy first, direct backend fallback
    // -----------------------------------------------------------------------

    function apiError(message, info) {
      const error = new Error(message || '请求失败')
      error.name = 'ApiError'
      error.status = 0
      error.code = ''
      error.kind = 'http'
      error.data = null
      error.starting = false
      if (info) Object.assign(error, info)
      return error
    }

    function buildRequestUrl(route, mode, query) {
      const clean = String(route || '').replace(/^\/+/, '')
      let base
      if (mode === 'direct') {
        base = clean === 'health' ? `${DIRECT_BASE}/health` : `${DIRECT_BASE}/api/${clean}`
      } else {
        base = clean === 'health' ? `${PROXY_ROOT}/health` : `${PROXY_ROOT}/${clean}`
      }
      if (query && typeof query === 'object') {
        const params = new URLSearchParams()
        for (const key of Object.keys(query)) {
          const value = query[key]
          if (value === undefined || value === null || value === '') continue
          params.set(key, String(value))
        }
        const qs = params.toString()
        if (qs) return `${base}?${qs}`
      }
      return base
    }

    async function requestOnce(route, options, mode, apiKey) {
      const url = buildRequestUrl(route, mode, options.query)
      const controller = new AbortController()
      const timeoutMs = options.timeoutMs || REQUEST_TIMEOUT_MS
      const timer = setTimeout(() => { try { controller.abort() } catch { /* noop */ } }, timeoutMs)
      const headers = { accept: 'application/json' }
      // Human panel gesture: backend requires X-Galaxy-Admin for core-persona
      // confirm/rollback/confirmed update/promote. Agent tools never send it.
      headers['x-galaxy-admin'] = '1'
      if (mode === 'direct' && apiKey) headers['x-galaxy-key'] = apiKey
      let body
      if (options.body !== undefined) {
        headers['content-type'] = 'application/json'
        body = JSON.stringify(options.body)
      }
      try {
        const response = await fetch(url, {
          method: options.method || 'GET',
          headers,
          body,
          cache: 'no-store',
          credentials: mode === 'proxy' ? 'same-origin' : 'omit',
          signal: controller.signal,
        })
        const text = await response.text()
        let data = null
        if (text) data = safeJsonParse(text, null)
        if (!response.ok) {
          const detail = isObj(data) ? String(data.error || data.message || '') : shortText(text, 120)
          throw apiError(detail || `HTTP ${response.status}`, {
            status: response.status,
            code: isObj(data) ? String(data.code || '') : '',
            data,
            kind: 'http',
            starting: isObj(data) && data.starting === true,
          })
        }
        if (text && data === null) return { ok: true, text }
        return isObj(data) ? data : { ok: true, data }
      } catch (error) {
        if (error && error.name === 'ApiError') throw error
        if (controller.signal.aborted) throw apiError('请求超时', { kind: 'timeout' })
        throw apiError(`网络错误：${shortText(error && error.message ? error.message : String(error), 120)}`, { kind: 'network' })
      } finally {
        clearTimeout(timer)
      }
    }

    function shouldFallback(error) {
      if (!error || error.name !== 'ApiError') return false
      if (error.kind === 'network' || error.kind === 'timeout') return true
      return [401, 403, 404, 405, 502, 503, 504].includes(error.status)
    }

    async function requestGalaxy(route, options, connection) {
      const mode = connection.mode === 'direct' ? 'direct' : 'proxy'
      const apiKey = connection.apiKey || ''
      const other = mode === 'proxy' ? 'direct' : 'proxy'
      try {
        const data = await requestOnce(route, options, mode, apiKey)
        return { data, mode }
      } catch (error) {
        if (String(route || '').replace(/^\/+/, '').startsWith('_phone/')) throw error
        if (!shouldFallback(error)) throw error
        try {
          const data = await requestOnce(route, options, other, apiKey)
          return { data, mode: other }
        } catch (second) {
          // A 502 from the Host proxy saying the backend is starting/offline is
          // the most useful message; keep it when the direct attempt also fails.
          if (mode === 'proxy' && error.status === 502 && (error.code === 'BACKEND_UNAVAILABLE' || error.starting)) {
            if (second.kind === 'network' || second.kind === 'timeout' || second.status === 404 || second.status >= 500) throw error
          }
          if (second.kind === 'network' || second.kind === 'timeout' || second.status >= 500) throw second
          throw error
        }
      }
    }

    // -----------------------------------------------------------------------
    // Hooks + shared UI
    // -----------------------------------------------------------------------

    function usePolling(fetcher, deps) {
      const [snapshot, setSnapshot] = useState({ data: null, error: '', loading: true, syncedAt: 0 })
      const [tick, setTick] = useState(0)
      const fetcherRef = useRef(fetcher)
      fetcherRef.current = fetcher
      useEffect(() => {
        let active = true
        let running = false
        let timer = null
        const run = async () => {
          if (running) return
          running = true
          try {
            const data = await fetcherRef.current()
            if (!active) return
            setSnapshot((prev) => ({ data: data === undefined ? prev.data : data, error: '', loading: false, syncedAt: Date.now() }))
          } catch (error) {
            if (!active) return
            setSnapshot((prev) => ({ ...prev, error: shortText(error && error.message ? error.message : String(error), 240), loading: false }))
          } finally {
            running = false
          }
        }
        void run()
        timer = setInterval(() => { void run() }, POLL_MS)
        return () => {
          active = false
          if (timer) clearInterval(timer)
        }
      }, [...(deps || []), tick])
      return {
        ...snapshot,
        reload: () => setTick((value) => value + 1),
      }
    }

    function Glyph({ id }) {
      return h('svg', {
        width: 14, height: 14, viewBox: '0 0 16 16', fill: 'none', stroke: 'currentColor',
        strokeWidth: 1.4, strokeLinecap: 'round', strokeLinejoin: 'round', 'aria-hidden': true,
      }, h('path', { d: GLYPHS[id] || GLYPHS.overview }))
    }

    function PollBanner({ poll, onRetry, label }) {
      if (!poll.error) return null
      return h('div', { className: 'gp-banner err', role: 'status' },
        h('span', { className: 'gp-grow' }, `${poll.data ? '刷新失败（显示上次成功数据）：' : `${label || '加载'}失败：`}${poll.error}`),
        h('button', { type: 'button', className: 'sm', onClick: onRetry || poll.reload }, '重试'))
    }

    function Notice({ notice }) {
      if (!notice) return null
      const tone = notice.tone === 'err' ? 'err' : notice.tone === 'warn' ? 'warn' : 'ok'
      return h('div', { className: `gp-banner ${tone}`, role: 'status' }, h('span', { className: 'gp-grow' }, notice.text))
    }

    function Field({ label, hint, children, grow }) {
      return h('label', { className: `gp-field${grow ? ' grow' : ''}` },
        h('span', { className: 'gp-fieldlabel' }, label),
        children,
        hint ? h('span', { className: 'gp-faint' }, hint) : null)
    }

    function Check({ checked, onChange, children, disabled }) {
      return h('label', { className: 'gp-check' },
        h('input', { type: 'checkbox', checked: Boolean(checked), disabled, onChange: (event) => onChange(event.target.checked) }),
        h('span', null, children))
    }

    function Badge({ tone, children }) {
      return h('span', { className: `gp-badge${tone ? ` ${tone}` : ''}` }, children)
    }

    function Empty({ children }) {
      return h('div', { className: 'gp-empty' }, children)
    }

    function JsonPre({ value, tall }) {
      return h('pre', { className: `gp-pre${tall ? ' tall' : ''}` }, typeof value === 'string' ? value : jsonText(value))
    }

    function KeyValue({ rows }) {
      const items = asArray(rows).filter((row) => row && row[1] !== undefined && row[1] !== null && row[1] !== '')
      if (!items.length) return null
      return h('dl', { className: 'gp-kv' }, items.map((row, index) => h(React.Fragment, { key: row[0] || index },
        h('dt', null, row[0]),
        h('dd', null, row[1]))))
    }

    function countText(counts, keys) {
      return keys.map(([key, label]) => `${label} ${counts && counts[key] !== undefined ? counts[key] : '?'}`).join(' · ')
    }

    // -----------------------------------------------------------------------
    // Overview
    // -----------------------------------------------------------------------

    function OverviewTab(props) {
      const { api, online, refreshTick, navigate, openThread, openEvent, openCue, threadId, mode, apiKey, onSaveKey, reloadAll } = props
      const statePoll = usePolling(() => api('state', { timeoutMs: 9000 }), [refreshTick])
      const data = statePoll.data
      const [keyDraft, setKeyDraft] = useState(apiKey || '')
      const [busyKey, setBusyKey] = useState('')
      const [notice, setNotice] = useState(null)
      useEffect(() => { setKeyDraft(apiKey || '') }, [apiKey])

      const confirmProposal = async (proposal, approved) => {
        const id = proposal && proposal.id
        if (!id || busyKey) return
        setBusyKey(id)
        setNotice(null)
        try {
          const result = await api('persona/confirm', { method: 'POST', body: { proposal_id: id, approved } })
          setNotice({ tone: 'ok', text: approved ? `提案 ${id} 已通过${result && result.version !== undefined ? `（人格 v${result.version}）` : ''}` : `提案 ${id} 已驳回` })
          statePoll.reload()
          reloadAll(false)
        } catch (error) {
          setNotice({ tone: 'err', text: `处理提案失败：${error.message || error}` })
        } finally {
          setBusyKey('')
        }
      }

      const detail = stateParts(data)
      const persona = detail.persona
      const counts = detail.counts
      const upstream = detail.upstream
      const worker = detail.local_worker
      const selfState = detail.self_state
      const pendingProposals = asArray(data && data.pending_proposals)
      const pendingOutbox = asArray(data && data.pending_outbox)
      const threads = asArray(data && data.threads)
      const cues = asArray(data && data.cues)
      const recentEvents = asArray(data && data.recent_events)

      return h('div', { className: 'gp-tab' },
        h(PollBanner, { poll: statePoll, label: '读取总览' }),
        h(Notice, { notice }),
        !data && statePoll.loading ? h(Empty, null, '正在读取 Galaxy 人格中枢…') : null,
        !data && !statePoll.loading && statePoll.error ? h(Empty, null,
          '暂时无法读取中枢状态。请确认后端已启动；面板会优先经 /api/galaxy 代理，失败时自动直连 127.0.0.1:18083。',
          h('div', { className: 'gp-row', style: { justifyContent: 'center', marginTop: '8px' } },
            h('button', { type: 'button', className: 'primary', onClick: () => { statePoll.reload(); reloadAll(true) } }, '重新加载'))) : null,
        data ? h(React.Fragment, null,
          h('div', { className: 'gp-grid' },
            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-row between' },
                h('h2', null, '人格'),
                h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('persona') }, '查看人格 →')),
              h('div', { className: 'gp-row', style: { gap: '10px', alignItems: 'baseline' } },
                h('span', { style: { fontSize: '18px', fontWeight: 650 } }, persona.identity || '未知'),
                h(Badge, { tone: 'info' }, `v${persona.version === undefined ? '?' : persona.version}`),
                persona.pending_proposals ? h(Badge, { tone: 'warn' }, `待确认提案 ${persona.pending_proposals}`) : null,
                persona.persistent_roles ? h(Badge, null, `持久角色 ${persona.persistent_roles}`) : null),
              h('p', { className: 'gp-muted' }, `digest ${shortText(persona.digest || '—', 16)}${persona.updated_at ? ` · 更新于 ${fmtTime(persona.updated_at)}` : ''}`),
              h('div', { className: 'gp-stats' },
                h('div', { className: 'gp-stat' }, h('b', null, counts.threads === undefined ? '—' : counts.threads), h('span', null, '线程')),
                h('div', { className: 'gp-stat' }, h('b', null, counts.events === undefined ? '—' : counts.events), h('span', null, '事件')),
                h('div', { className: 'gp-stat' }, h('b', null, counts.active_memories === undefined ? (counts.memories === undefined ? '—' : counts.memories) : counts.active_memories), h('span', null, '活跃记忆')),
                h('div', { className: 'gp-stat' }, h('b', null, counts.actions === undefined ? '—' : counts.actions), h('span', null, '动作')),
                h('div', { className: 'gp-stat' }, h('b', null, counts.outbox_pending === undefined ? '—' : counts.outbox_pending), h('span', null, '待发 Outbox')),
                h('div', { className: 'gp-stat' }, h('b', null, counts.proposals_pending === undefined ? '—' : counts.proposals_pending), h('span', null, '待确认提案')))),
            h('section', { className: 'gp-card' },
              h('h2', null, '运行状态'),
              h(KeyValue, { rows: [
                ['上游', `${upstream.mode || '未知'}${upstream.configured ? '' : '（未配置，使用 mock）'}${upstream.model ? ` · ${upstream.model}` : ''}`],
                ['本地 Worker', `${worker.mode || '未知'}${worker.enabled ? '' : '（未启用）'}${worker.model ? ` · ${worker.model}` : ''}`],
                ['本地作业', counts.local_jobs === undefined ? '—' : String(counts.local_jobs)],
                ['提示词版本', counts.prompt_versions === undefined ? '—' : String(counts.prompt_versions)],
                ['线程 / 动作', `${counts.threads === undefined ? '?' : counts.threads} / ${counts.actions === undefined ? '?' : counts.actions}`],
                ['事件', counts.events === undefined ? '?' : String(counts.events)],
              ] }),
              selfState ? h('div', { className: 'gp-col' },
                h('h3', null, '自我状态'),
                h('p', { className: 'gp-muted gp-preline' }, selfState.summary || '暂无动作'),
                asArray(selfState.did).length ? h('p', { className: 'gp-muted gp-preline' }, `做了：${selfState.did.slice(0, 4).map((item) => item.label || [item.intent, item.target].filter(Boolean).join(' ') || item.kind || '动作').join('；')}`) : null,
                asArray(selfState.failed).length ? h('p', { className: 'gp-err gp-preline' }, `失败：${selfState.failed.slice(0, 3).map((item) => `${[item.intent, item.target].filter(Boolean).join(' ') || item.kind || '动作'}${item.error ? `（${shortText(item.error, 40)}）` : ''}`).join('；')}`) : null,
                asArray(selfState.pending_outbox).length ? h('p', { className: 'gp-warn gp-preline' }, `待发：${selfState.pending_outbox.slice(0, 3).map((item) => shortText(item.content || '', 46)).join('；')}`) : null) : null,
              h('div', { className: 'gp-row' },
                h('button', { type: 'button', className: 'sm', onClick: () => navigate('selfcore') }, '自我核心 →'),
                h('button', { type: 'button', className: 'sm', onClick: () => navigate('actions') }, '动作账本 →'),
                h('button', { type: 'button', className: 'sm', onClick: () => navigate('worker') }, '本地 Worker →')))),

          pendingProposals.length ? h('section', { className: 'gp-card' },
            h('h2', null, `待确认人格提案（${pendingProposals.length}）`),
            h('p', { className: 'gp-muted' }, '通过会立即应用并生成新版本（core 字段需要用户明确同意）；驳回不改人格。'),
            h('ul', { className: 'gp-list' }, pendingProposals.map((proposal) => {
              const id = proposal.id || '?'
              return h('li', { key: id, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h('span', { className: 'gp-mono' }, id),
                  h(Badge, { tone: 'warn' }, proposal.status || 'pending'),
                  h('span', { className: 'gp-grow gp-muted' }, `${proposal.group || proposal.group_name || '?'}.${proposal.field || '?'}`)),
                h('p', { className: 'gp-preline' }, `${shortText(valueText(proposal.old_value !== undefined ? proposal.old_value : proposal.old, 120), 90)} → ${shortText(valueText(proposal.new_value !== undefined ? proposal.new_value : proposal.new, 200), 140)}`),
                proposal.reason ? h('p', { className: 'gp-muted' }, `理由：${shortText(proposal.reason, 160)}`) : null,
                h('div', { className: 'gp-row' },
                  h('button', { type: 'button', className: 'primary sm', disabled: busyKey === id, onClick: () => confirmProposal(proposal, true) }, busyKey === id ? '处理中…' : '通过提案'),
                  h('button', { type: 'button', className: 'danger sm', disabled: busyKey === id, onClick: () => confirmProposal(proposal, false) }, '驳回')))
            }))) : null,

          h('div', { className: 'gp-grid' },
            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-row between' },
                h('h2', null, '待发 Outbox'),
                h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('outbox') }, '全部 →')),
              pendingOutbox.length
                ? h('ul', { className: 'gp-list' }, pendingOutbox.slice(0, 5).map((item, index) => h('li', { key: item.id || `outbox-${index}`, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-mono' }, item.id || 'out'),
                    h(Badge, { tone: 'warn' }, item.status || 'pending'),
                    h('span', { className: 'gp-muted' }, item.target && typeof item.target === 'object' ? `${item.target.channel || '?'}→${item.target.to || '?'}` : '')),
                  h('p', { className: 'gp-muted' }, shortText(item.content || '', 120)))))
                : h('p', { className: 'gp-muted' }, '没有待发消息。')),
            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-row between' },
                h('h2', null, '最近线程'),
                h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('chat') }, '对话 →')),
              threads.length
                ? h('ul', { className: 'gp-list' }, threads.slice(0, 5).map((thread) => h('li', { key: thread.id, className: 'gp-item clickable', onClick: () => openThread(thread.id) },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-grow' }, shortText(thread.title || '未命名线程', 40)),
                    thread.active_role && thread.active_role.name ? h(Badge, { tone: 'info' }, `角色 ${thread.active_role.name}`) : null,
                    h(Badge, null, `${thread.event_count === undefined ? '?' : thread.event_count} 事件`)),
                  h('div', { className: 'gp-faint gp-mono' }, `${thread.id}${thread.updated_at ? ` · ${fmtTime(thread.updated_at)}` : ''}${threadId === thread.id ? ' · 当前' : ''}`))))
                : h('p', { className: 'gp-muted' }, '还没有线程。去「对话」发第一条消息。'))),

          cues.length ? h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '线索'),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('cues') }, '全部线索 →')),
            h('div', { className: 'gp-chips' }, cues.slice(0, 14).map((cue) => h('button', {
              key: cue.cue || JSON.stringify(cue), type: 'button', className: 'gp-chip', title: `出现 ${cue.count || 0} 次 · 点击查看相关事件`,
              onClick: () => openCue(cue.cue || ''),
            }, `${cue.cue || '?'} · ${cue.count === undefined ? '?' : cue.count}`)))) : null,

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '最近事件'),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('events') }, '事件流 →')),
            recentEvents.length
              ? h('ul', { className: 'gp-list' }, recentEvents.map((event) => h('li', {
                key: event.id || `${event.seq}-${event.topic}`, className: 'gp-item clickable', onClick: () => openEvent(event.id),
              },
                h('div', { className: 'gp-itemhead' },
                  h('span', { className: 'gp-mono gp-faint' }, `#${event.seq === undefined ? '?' : event.seq}`),
                  h(Badge, { tone: event.roleplay ? 'info' : '' }, event.topic || '?'),
                  event.thread_id ? h('span', { className: 'gp-faint gp-mono' }, event.thread_id) : null,
                  h('span', { className: 'gp-grow' }),
                  h('span', { className: 'gp-faint' }, fmtClock(event.occurred_at || event.known_at))),
                h('p', { className: 'gp-muted' }, payloadPreview(event, 130)))))
              : h('p', { className: 'gp-muted' }, '还没有事件。')),

          h('section', { className: 'gp-card' },
            h('h2', null, '连接与认证'),
            h('p', { className: 'gp-muted' }, mode === 'proxy' ? `当前经 DSH Host 代理（${PROXY_ROOT}/*）连接本部署的隔离后端，不直连其他实例。` : `当前直连后端（${DIRECT_BASE}）。`),
            h('div', { className: 'gp-row' },
              h(Badge, { tone: online ? 'ok' : 'err' }, online ? '后端在线' : '后端离线'),
              h(Badge, null, mode === 'direct' ? '当前：直连回退' : '当前：DSH 代理'),
              h('span', { className: 'gp-faint' }, `线程映射：${threadId || '未选择'}`)),
            h('div', { className: 'gp-formrow' },
              h(Field, { label: '直连 API Key（可选，仅回退时使用）', grow: true },
                h('input', {
                  type: 'password', value: keyDraft, autoComplete: 'off', placeholder: '后端设置了 GALAXY_PLUGIN_API_KEY 时填写',
                  onChange: (event) => setKeyDraft(event.target.value),
                })),
              h('button', {
                type: 'button', className: 'primary', onClick: () => { onSaveKey(keyDraft.trim()); setNotice({ tone: 'ok', text: keyDraft.trim() ? '已保存直连 API Key（仅存在浏览器 localStorage）' : '已清除直连 API Key' }) },
              }, '保存'),
              h('button', { type: 'button', onClick: () => { onSaveKey(''); setKeyDraft(''); setNotice({ tone: 'ok', text: '已清除直连 API Key' }) } }, '清除')),
            h('p', { className: 'gp-faint' }, '经 /api/galaxy 代理时由 Host 插件注入 X-Galaxy-Key，不需要在此填写；Key 不会显示在页面或日志中。'),
            h('div', { className: 'gp-row' }, h('button', { type: 'button', className: 'sm', onClick: () => reloadAll(true) }, '重新探测后端')))
        ) : null)
    }

    // Overview's state shape guard: keep property access total even if a
    // backend returns partial data while starting up.
    function stateParts(data) {
      const safe = isObj(data) ? data : {}
      return {
        persona: isObj(safe.persona) ? safe.persona : {},
        counts: isObj(safe.counts) ? safe.counts : {},
        upstream: isObj(safe.upstream) ? safe.upstream : {},
        local_worker: isObj(safe.local_worker) ? safe.local_worker : {},
        self_state: isObj(safe.self_state) ? safe.self_state : null,
      }
    }

    // -----------------------------------------------------------------------
    // Self core (concept-map projection: 我/忆/脑/觉/识 + timeline/world model/pulse)
    // -----------------------------------------------------------------------

    function epistemicTone(value) {
      const s = String(value || '').toLowerCase()
      if (['executed', 'observed', 'user_said'].includes(s)) return 'ok'
      if (['roleplay', 'expressed'].includes(s)) return 'info'
      if (['predicted', 'pending'].includes(s)) return 'warn'
      if (['failed'].includes(s)) return 'err'
      return ''
    }

    function SelfCoreTab(props) {
      const { api, refreshTick, threadId, navigate } = props
      const poll = usePolling(async () => {
        const [selfCore, timeline, worldModel, extensions] = await Promise.all([
          api('self-core'),
          api('timeline', { query: { limit: 12, thread_id: threadId || undefined } }),
          api('world/model'),
          api('extensions').catch(() => null),
        ])
        // Prefer self_core.l4_gate; fall back to core.jue.memory_gate, then /api/l4-gate.
        let gate = selfCore && isObj(selfCore.l4_gate) ? selfCore.l4_gate : null
        if (!gate && selfCore && isObj(selfCore.core) && isObj(selfCore.core.jue) && isObj(selfCore.core.jue.memory_gate)) {
          gate = {
            state: selfCore.core.jue.memory_gate,
            bindings: asArray(selfCore.core.jue.gate_bindings),
            active_cues: asArray(selfCore.core.jue.memory_gate.active_cues),
            note: '',
          }
        }
        if (!gate) {
          try {
            const fallback = await api('l4-gate', { query: { thread_id: threadId || undefined } })
            if (isObj(fallback)) gate = fallback
          } catch { gate = null }
        }
        return { selfCore, timeline, worldModel, extensions, gate }
      }, [refreshTick, threadId])

      const data = isObj(poll.data) ? poll.data : null
      const sc = data && isObj(data.selfCore) ? data.selfCore : null
      const tl = data && isObj(data.timeline) ? data.timeline : null
      const wm = data && isObj(data.worldModel) ? data.worldModel : null
      const exts = data && isObj(data.extensions) ? data.extensions : null
      const core = sc && isObj(sc.core) ? sc.core : {}
      const wo = isObj(core.wo) ? core.wo : {}
      const yi = isObj(core.yi) ? core.yi : {}
      const nao = isObj(core.nao) ? core.nao : {}
      const jue = isObj(core.jue) ? core.jue : {}
      const shi = isObj(core.shi) ? core.shi : {}
      const emotion = sc && isObj(sc.emotion) ? sc.emotion : {}
      const values = sc && isObj(sc.values) ? sc.values : {}
      const pulse = sc && isObj(sc.pulse) ? sc.pulse : {}
      const pulseModules = asArray(pulse.modules)
      const timelineItems = asArray(tl && tl.items)
      const timeRiver = sc && isObj(sc.time_river) ? sc.time_river : {}
      const observed = wm && isObj(wm.observed) ? wm.observed : {}
      const observedCounts = wm && isObj(wm.observed_counts) ? wm.observed_counts : null
      const branches = asArray(wm && wm.predicted_branches)
      const roleplayRecent = asArray(wm && wm.roleplay_recent)
      const worker = isObj(jue.worker) ? jue.worker : {}
      const provider = isObj(nao.provider) ? nao.provider : {}
      const planning = isObj(nao.planning) ? nao.planning : {}
      const lastPrompt = isObj(nao.last_prompt) ? nao.last_prompt : null
      const selfState = isObj(shi.self_state) ? shi.self_state : null
      const activeRole = isObj(wo.active_role) ? wo.active_role.name : (typeof wo.active_role === 'string' ? wo.active_role : '')
      const persistentRoles = asArray(wo.persistent_roles).map((role) => (isObj(role) ? role.name : String(role))).filter(Boolean)
      const hooks = asArray(exts && exts.hooks)
      const extHooks = hooks.length
        ? hooks
        : [{ name: 'world', method: 'POST', path: '/api/ext/world', description: '3D/embodiment/external-world adapter hook (observation/state/action). No built-in 3D renderer.', kinds: ['observation', 'state', 'action'] }]

      // L4 memory gate / overthinking circuit card (self_core.l4_gate or /api/l4-gate).
      const gate = data && isObj(data.gate) ? data.gate : null
      const gateWrapper = gate && (Object.hasOwn(gate, 'state') || Object.hasOwn(gate, 'bindings') || gate.circuit || gate.mode_label || gate.openness !== undefined)
        ? (Object.hasOwn(gate, 'state') || Object.hasOwn(gate, 'bindings') ? gate : { state: gate, bindings: [], active_cues: [] })
        : null
      const gateState = gateWrapper && isObj(gateWrapper.state) ? gateWrapper.state : null
      const gateBindings = asArray(gateWrapper && gateWrapper.bindings)
      const gateCues = asArray(gateWrapper && gateWrapper.active_cues).length ? gateWrapper.active_cues : asArray(gateState && gateState.active_cues)
      const gateNote = (gateWrapper && gateWrapper.note) || (gateState && gateState.note) || ''
      const gateThread = (gateState && gateState.thread_id) || (gate && gate.thread_id) || threadId || ''

      // L4 tacit imagery / feelings / associations (默契交互：贴片不是动机指令).
      const tacitText = (value) => (typeof value === 'string' ? value : (isObj(value) ? String(value.text || value.label || '') : '')).trim()
      const tacitRaw = isObj(jue.tacit) ? jue.tacit : (sc && isObj(sc.l4) && isObj(sc.l4.tacit) ? sc.l4.tacit : null)
      const tacitImagery = asArray(tacitRaw && tacitRaw.imagery).map(tacitText).filter(Boolean)
      const tacitFeelings = asArray(tacitRaw && tacitRaw.feelings).map(tacitText).filter(Boolean)
      const tacitAssociations = asArray(tacitRaw && tacitRaw.associations).map(tacitText).filter(Boolean)
      const tacit = tacitImagery.length || tacitFeelings.length || tacitAssociations.length
        ? { mode: (tacitRaw && tacitRaw.mode) || '', imagery: tacitImagery, feelings: tacitFeelings, associations: tacitAssociations, note: (tacitRaw && tacitRaw.note) || '' }
        : null

      return h('div', { className: 'gp-tab' },
        h(PollBanner, { poll, label: '读取自我核心' }),
        !data && poll.loading ? h(Empty, null, '正在读取自我核心与时间河…') : null,
        !data && !poll.loading && poll.error ? h(Empty, null, '暂时无法读取自我核心。请确认后端在线后重试。', h('div', { className: 'gp-row', style: { justifyContent: 'center', marginTop: '8px' } }, h('button', { type: 'button', className: 'primary', onClick: poll.reload }, '重试'))) : null,
        data ? h(React.Fragment, null,
          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('div', { className: 'gp-col', style: { gap: '3px' } },
                h('h2', null, '自我核心（忆·脑·觉·识·我）'),
                h('div', { className: 'gp-motto' }, sc && sc.motto ? sc.motto : '脑以思，忆以承，觉以应，识以知我。'),
                h('p', { className: 'gp-muted' }, '五枢是同一中枢的功能投影，不是五个独立人格，也不代表主观体验/意识宣称；预测与角色扮演不等于事实。')),
              h('div', { className: 'gp-row' },
                h(Badge, { tone: 'info' }, `核心 v${sc && sc.version ? sc.version : '?'}`),
                sc && sc.time ? h(Badge, null, fmtTime(sc.time)) : null,
                h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新'))),
            h(KeyValue, { rows: [
              ['我', `${wo.identity || '?'}（人格 v${wo.version === undefined ? '?' : wo.version}）`],
              ['当前角色面具', activeRole || '无'],
              ['持久角色', persistentRoles.length ? persistentRoles.join('、') : '无'],
              ['反馈回路', sc && sc.feedback_loop ? shortText(sc.feedback_loop, 180) : '—'],
            ] })),

          h('div', { className: 'gp-faculties' },
            h('section', { className: 'gp-faculty' },
              h('div', { className: 'gp-facultyhead' }, h('strong', null, '我'), h(Badge, { tone: 'info' }, '同一性')),
              h('p', { className: 'gp-muted gp-preline' }, `身份：${wo.identity || '?'}；由中枢统一协调同一性、事件、记忆、世界与动作。`),
              wo.note ? h('p', { className: 'gp-faint' }, shortText(wo.note, 120)) : null),
            h('section', { className: 'gp-faculty' },
              h('div', { className: 'gp-facultyhead' }, h('strong', null, '忆'), h(Badge, { tone: 'info' }, `活跃 ${yi.memories_active === undefined ? '?' : yi.memories_active} / 总 ${yi.memories_total === undefined ? '?' : yi.memories_total}`)),
              asArray(yi.recent).length
                ? h('ul', { className: 'gp-list' }, asArray(yi.recent).slice(0, 4).map((item, index) => h('li', { key: item.id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-grow gp-muted' }, shortText(item.gist || '', 78)),
                    item.epistemic ? h(Badge, { tone: epistemicTone(item.epistemic) }, item.epistemic) : null,
                    item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null),
                  item.id ? h('span', { className: 'gp-faint gp-mono' }, item.id) : null)))
                : h('p', { className: 'gp-muted' }, '暂无可回顾的记忆。'),
              asArray(yi.cues).length ? h('div', { className: 'gp-chips' }, yi.cues.slice(0, 8).map((cue, index) => h('span', { key: `${cue}-${index}`, className: 'gp-chip static' }, cue))) : null,
              h('p', { className: 'gp-faint' }, `时间河 ${isObj(yi.time_river) ? (yi.time_river.events === undefined ? '?' : yi.time_river.events) : '?'} 事件${isObj(yi.time_river) && yi.time_river.last_at ? ` · 最近 ${fmtTime(yi.time_river.last_at)}` : ''}`)),
            h('section', { className: 'gp-faculty' },
              h('div', { className: 'gp-facultyhead' }, h('strong', null, '脑'), h(Badge, { tone: 'info' }, '推理规划')),
              h('p', { className: 'gp-muted gp-preline' }, `主模型：${provider.mode || '?'}${provider.model ? ` / ${provider.model}` : ''}；提示词版本 ${nao.prompt_versions === undefined ? '?' : nao.prompt_versions}${lastPrompt ? `；最近 ${shortText(lastPrompt.hash || '?', 12)}（${lastPrompt.chars === undefined ? '?' : lastPrompt.chars} 字）` : ''}`),
              planning.l4_summary ? h('p', { className: 'gp-muted gp-preline' }, `L4 摘要：${shortText(planning.l4_summary, 110)}`) : null,
              asArray(planning.recent_actions).length ? h('p', { className: 'gp-faint gp-preline' }, `最近动作：${asArray(planning.recent_actions).slice(0, 4).map((action) => action.label || [action.intent, action.target].filter(Boolean).join(':') || action.kind || '').filter(Boolean).join('；')}`) : null,
              asArray(planning.pending_outbox).length ? h('p', { className: 'gp-faint' }, `待发 Outbox：${asArray(planning.pending_outbox).length} 条`) : null),
            h('section', { className: 'gp-faculty' },
              h('div', { className: 'gp-facultyhead' }, h('strong', null, '觉'), h(Badge, { tone: 'info' }, `Worker ${worker.mode || '?'}`)),
              h('p', { className: 'gp-muted gp-preline' }, `${worker.model ? `模型 ${worker.model}；` : ''}${worker.enabled ? '本地 Worker 已启用' : '本地 Worker 未启用，使用启发式/回退'}；采用 ${jue.worker_used || '?'}`),
              asArray(jue.candidates).length
                ? h('ul', { className: 'gp-list' }, asArray(jue.candidates).slice(0, 4).map((candidate, index) => h('li', { key: index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    isObj(candidate) && candidate.kind ? h(Badge, { tone: 'info' }, candidate.kind) : null,
                    h('span', { className: 'gp-grow gp-muted' }, shortText(isObj(candidate) ? (candidate.text || candidate.content || '') : candidate, 96)),
                    isObj(candidate) && candidate.confidence !== undefined ? h('span', { className: 'gp-faint' }, Number(candidate.confidence).toFixed(2)) : null))))
                : h('p', { className: 'gp-muted' }, '暂无直觉/修复候选。'),
              jue.note ? h('p', { className: 'gp-faint' }, shortText(jue.note, 110)) : null),
            h('section', { className: 'gp-faculty' },
              h('div', { className: 'gp-facultyhead' }, h('strong', null, '识'), h(Badge, { tone: shi.pending_proposals ? 'warn' : 'info' }, `待确认提案 ${shi.pending_proposals === undefined ? '?' : shi.pending_proposals}`)),
              selfState ? h('p', { className: 'gp-muted gp-preline' }, `自我状态：${shortText(selfState.summary || '还没有动作', 110)}`) : null,
              asArray(shi.values).length ? h('p', { className: 'gp-muted gp-preline' }, `价值：${valueText(shi.values, 150)}`) : null,
              asArray(shi.boundaries).length ? h('p', { className: 'gp-muted gp-preline' }, `边界：${valueText(shi.boundaries, 150)}`) : null,
              asArray(shi.known_limits).length ? h('p', { className: 'gp-faint gp-preline' }, `已知限制：${asArray(shi.known_limits).slice(0, 4).map((item) => shortText(item, 36)).join('；')}`) : null)),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('div', { className: 'gp-col', style: { gap: '2px' } },
                h('h2', null, 'L4 记忆入口 · 过思考回路'),
                h('span', { className: 'gp-faint' }, `线程 ${gateThread || '最近记录'}${gateState && gateState.turn_count !== undefined ? ` · 第 ${gateState.turn_count} 轮` : ''} · 记忆是背景影响，不是每句必引用`)),
              h('div', { className: 'gp-row' },
                gateState ? h(Badge, { tone: gateState.circuit === 'high_power' ? 'info' : 'ok' }, gateState.mode_label || (gateState.circuit === 'high_power' ? '高功耗深思' : '低功耗表层')) : h(Badge, { tone: 'warn' }, '暂无门控记录'),
                gateState && gateState.stage ? h(Badge, null, gateState.stage) : null,
                h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新'))),
            gateState
              ? h(React.Fragment, null,
                h('div', { className: 'gp-row', style: { gap: '6px' } },
                  h(Badge, { tone: 'info' }, `开放度 ${fmt2(gateState.openness)}`),
                  h(Badge, null, `持续性 ${fmt2(gateState.persistence)}`),
                  h(Badge, null, `强度 ${fmt2(gateState.intensity)}`),
                  h(Badge, null, `容量 ${gateState.gate_size === undefined ? '—' : gateState.gate_size}`),
                  h(Badge, null, `L3 ${gateState.l3_count === undefined ? '—' : gateState.l3_count} / L4 ${gateState.l4_count === undefined ? gateBindings.length : gateState.l4_count}`),
                  gateState.influence !== undefined ? h(Badge, null, `影响权重 ${fmt2(gateState.influence)}`) : null,
                  gateState.turn_count !== undefined ? h(Badge, null, `轮次 ${gateState.turn_count}`) : null),
                gateState.reason ? h('p', { className: 'gp-muted gp-preline' }, `判定：${shortText(gateState.reason, 170)}`) : null,
                h('div', { className: 'gp-col', style: { gap: '4px' } },
                  h('span', { className: 'gp-faint' }, `活跃线索热度（${gateCues.length}；current=当前轮命中）`),
                  gateCues.length
                    ? h('div', { className: 'gp-chips' }, gateCues.slice(0, 8).map((cue, index) => h('span', {
                      key: `${cue.cue || 'cue'}-${index}`, className: 'gp-chip static', title: cue.current ? '当前轮命中' : '历史热度（非当前轮）',
                    }, `${cue.cue || '?'} · 热度 ${fmt2(cue.heat)}${cue.hits !== undefined ? ` · 命中 ${cue.hits}` : ''}${cue.current ? ' · 当前' : ''}`)))
                    : h('span', { className: 'gp-faint' }, '暂无活跃线索。')),
                h('div', { className: 'gp-col', style: { gap: '4px' } },
                  h('span', { className: 'gp-faint' }, `绑定记忆（${gateBindings.length}；高功耗回路下随话题持续/强度/线索热度逐渐绑定）`),
                  gateBindings.length
                    ? h('ul', { className: 'gp-list' }, gateBindings.slice(0, 6).map((binding, index) => h('li', { key: binding.memory_id || `binding-${index}`, className: 'gp-item' },
                      h('div', { className: 'gp-itemhead' },
                        h('span', { className: 'gp-grow gp-muted' }, shortText(binding.gist || binding.memory_id || '', 96)),
                        binding.memory_id ? h('span', { className: 'gp-faint gp-mono' }, binding.memory_id) : null,
                        binding.active === false ? h(Badge, { tone: 'warn' }, '非活跃') : null,
                        h(Badge, { tone: 'info' }, `强度 ${fmt2(binding.strength)}`),
                        binding.hits !== undefined ? h(Badge, null, `命中 ${binding.hits}`) : null),
                      asArray(binding.via_cues).length ? h('span', { className: 'gp-faint' }, `经由线索：${asArray(binding.via_cues).slice(0, 6).join('、')}`) : null)))
                    : h('span', { className: 'gp-faint' }, '暂无绑定记忆；低功耗表层或话题刚开始时，L4 绑定层尚未形成。')))
              : h('p', { className: 'gp-muted' }, '还没有 L4 门控记录；发起一次对话后开始累积话题持续性与线索热度。'),
            tacit
              ? h('div', { className: 'gp-col', style: { gap: '4px', marginTop: '4px' } },
                h('span', { className: 'gp-faint' }, `默契贴片（${tacit.mode === 'high_power' ? '高功耗深思' : tacit.mode === 'low_power' ? '低功耗表层' : '潜意识'}；只贴画面/感受/联想，不是动机指令，也不是引用清单）`),
                h('div', { className: 'gp-chips' }, [
                  ...tacit.imagery.slice(0, 3).map((item, index) => h('span', { key: `tacit-img-${index}`, className: 'gp-chip static' }, `画面 · ${shortText(item, 42)}`)),
                  ...tacit.feelings.slice(0, 3).map((item, index) => h('span', { key: `tacit-feel-${index}`, className: 'gp-chip static' }, `感受 · ${shortText(item, 42)}`)),
                  ...tacit.associations.slice(0, 5).map((item, index) => h('span', { key: `tacit-assoc-${index}`, className: 'gp-chip static' }, `联想 · ${shortText(item, 42)}`)),
                ]),
                h('p', { className: 'gp-faint gp-preline' }, tacit.note || '潜意识贴片：只贴画面/感受/联想，不是动机指令；由表层自然接住/秒懂；对不上就忽略。'),
                h('p', { className: 'gp-faint' }, '若与当前话头自然对上，就像念头自己冒出来一样带出；不必主动讲解内部 L4 机制或逐条复述，若用户问起可自然说明是突然想到/联想到的（不编造经历），被问及是否受记忆/提示影响时可如实说明；对不上就忽略。')) : null,
            h('p', { className: 'gp-faint gp-preline' }, gateNote || '记忆是背景影响，不是每句必引用；低功耗表层多数话只走表层，高功耗深思时才逐渐绑定 L4；切换话题入口回落并衰减；L3 恢复不等于已绑定。'),
            h('p', { className: 'gp-faint' }, '高/低功耗是过思考回路，不是内容安全门禁；记忆入口随话题持续、强度与线索热度渐变，切换话题会回落。')),

          h('div', { className: 'gp-grid wide' },
            h('section', { className: 'gp-card' },
              h('h2', null, '情绪与注意'),
              h(KeyValue, { rows: [
                ['mood / arousal', `${emotion.mood === undefined ? '?' : emotion.mood} / ${emotion.arousal === undefined ? '?' : emotion.arousal}`],
                ['威胁敏感', emotion.threat_sensitivity === undefined ? '—' : String(emotion.threat_sensitivity)],
                ['注意方向', emotion.attention_bias || '—'],
                ['反应倾向', emotion.response_tendency || '—'],
                ['说明', emotion.note || '情绪影响注意方向与反应倾向；不是免责或表演借口。'],
              ] })),
            h('section', { className: 'gp-card' },
              h('h2', null, '价值观与取舍'),
              h('p', { className: 'gp-muted gp-preline' }, `价值：${valueText(asArray(values.values).length ? values.values : shi.values, 230)}`),
              h('p', { className: 'gp-muted gp-preline' }, `边界：${valueText(asArray(values.boundaries).length ? values.boundaries : shi.boundaries, 230)}`),
              asArray(values.arbitration).length
                ? h('ul', { className: 'gp-list' }, asArray(values.arbitration).map((item, index) => h('li', { key: index, className: 'gp-item' }, h('span', { className: 'gp-muted' }, shortText(item, 170)))))
                : null)),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '时间河'),
              h('div', { className: 'gp-row' },
                h('span', { className: 'gp-faint' }, `总事件 ${tl && tl.total !== undefined ? tl.total : (timeRiver.total_events === undefined ? '?' : timeRiver.total_events)}`),
                navigate ? h('button', { type: 'button', className: 'sm ghost', onClick: () => navigate('events') }, '事件流 →') : null)),
            h('p', { className: 'gp-faint' }, tl && tl.epistemic_note ? tl.epistemic_note : (timeRiver.epistemic_note || '亲历=executed/observed/user_said；预测/角色=roleplay/predicted；推断=inferred；待确认/待发=pending；失败=failed。')),
            timelineItems.length
              ? h('ul', { className: 'gp-list gp-scroll' }, timelineItems.map((item, index) => {
                const delta = isObj(item.state_delta) ? item.state_delta : {}
                const extra = delta.action_id ? `action ${delta.action_id}` : delta.memory_id ? `mem ${delta.memory_id}` : delta.outbox_id ? `outbox ${delta.outbox_id}` : ''
                return h('li', { key: item.id || `${item.seq}-${index}`, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-faint gp-mono' }, `#${item.seq === undefined ? '?' : item.seq}`),
                    h(Badge, { tone: epistemicTone(item.epistemic) }, item.epistemic || 'record'),
                    h(Badge, { tone: item.roleplay ? 'info' : '' }, item.topic || '?'),
                    item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                    h('span', { className: 'gp-grow' }),
                    h('span', { className: 'gp-faint' }, fmtTime(item.at || item.known_at))),
                  h('p', { className: 'gp-muted gp-preline' }, shortText(item.summary || '', 190)),
                  extra ? h('span', { className: 'gp-faint gp-mono' }, extra) : null)
              }))
              : h('p', { className: 'gp-muted' }, '暂无时间河记录。')),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '世界模型：观察 vs 预测'),
              h('span', { className: 'gp-faint' }, '只读；预测分支不是事实')),
            h('div', { className: 'gp-row' },
              h(Badge, { tone: 'ok' }, `已观察 对象 ${observedCounts ? observedCounts.objects : asArray(observed.objects).length}`),
              h(Badge, { tone: 'ok' }, `容器 ${observedCounts ? observedCounts.containers : asArray(observed.containers).length}`),
              h(Badge, { tone: 'ok' }, `观察 ${observedCounts ? observedCounts.observations : asArray(observed.observations).length}`),
              h(Badge, { tone: 'warn' }, `预测分支 ${branches.length}`),
              observed.ticks !== undefined && observed.ticks !== null && observed.ticks !== '' ? h(Badge, null, `ticks ${observed.ticks}`) : null),
            h('p', { className: 'gp-faint' }, wm && wm.epistemic_rule ? wm.epistemic_rule : 'observed/executed 是亲历；predicted 是推演分支；roleplay/simulated 不入现实。'),
            branches.length
              ? h('ul', { className: 'gp-list' }, branches.slice(0, 8).map((branch, index) => h('li', { key: index, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h(Badge, { tone: branch.preconditions_met === false ? 'warn' : 'ok' }, branch.preconditions_met === false ? '条件不足' : '可执行'),
                  h(Badge, { tone: 'warn' }, 'predicted'),
                  h('span', { className: 'gp-grow' }, `${branch.intent || '?'}${branch.target ? ` → ${branch.target}` : ''}`),
                  h('span', { className: 'gp-faint gp-mono' }, branch.source || 'world_model')),
                isObj(branch.predicted_effects) && Object.keys(branch.predicted_effects).length ? h('p', { className: 'gp-faint gp-mono gp-preline' }, shortText(JSON.stringify(branch.predicted_effects), 190)) : null,
                branch.reason ? h('p', { className: 'gp-muted' }, shortText(branch.reason, 150)) : null)))
              : h('p', { className: 'gp-muted' }, '暂无预测分支。'),
            roleplayRecent.length ? h('div', { className: 'gp-col' },
              h('h3', null, '最近角色扮演动作（不入现实）'),
              h('p', { className: 'gp-muted gp-preline' }, roleplayRecent.slice(0, 4).map((action) => `${action.intent || '?'}${action.target ? `:${action.target}` : ''}（${action.status || '?'}）`).join('；'))) : null,
            h('p', { className: 'gp-faint' }, `扩展钩子：${wm && wm.extension && wm.extension.hook ? wm.extension.hook : 'POST /api/ext/world'}；3D/具身/外部世界适配器可接入，见下方「扩展接口」。`)),

          h('section', { className: 'gp-card' },
            h('h2', null, '脉 / 异步通信'),
            h('p', { className: 'gp-faint' }, pulse.async_note || '脉：各模块可独立收发；所有异步消息经 Outbox/事件日志；动作执行后由感知重新确认结果。'),
            pulseModules.length
              ? h('div', { className: 'gp-grid' }, pulseModules.map((module) => h('div', { key: module.name || module.label, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h(Badge, { tone: Number(module.count) > 0 ? 'info' : '' }, module.name || '?'),
                  h('span', { className: 'gp-grow gp-muted' }, shortText(module.label || '', 44)),
                  h('span', { className: 'gp-faint' }, `${module.count === undefined ? 0 : module.count} 次`)),
                module.last_at ? h('span', { className: 'gp-faint' }, `最近 ${fmtTime(module.last_at)}`) : null)))
              : null,
            h(KeyValue, { rows: [
              ['Outbox', `待发 ${isObj(pulse.outbox) ? (pulse.outbox.pending ?? 0) : (pulse.pending_outbox ?? 0)} / 已发 ${isObj(pulse.outbox) ? (pulse.outbox.sent ?? 0) : 0} / 失败 ${isObj(pulse.outbox) ? (pulse.outbox.failed ?? 0) : 0} / 死信 ${isObj(pulse.outbox) ? (pulse.outbox.dead ?? 0) : 0}`],
              ['待发通道', asArray(pulse.pending_by_channel).map((item) => `${item.channel || '?'}×${item.pending ?? 0}`).join('、') || '无'],
              ['本地作业', pulse.local_jobs === undefined ? '—' : String(pulse.local_jobs)],
              ['本地 Worker 模式', pulse.local_worker_mode || '—'],
            ] })),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '扩展接口（外部世界 / 3D / 具身）'),
              h('div', { className: 'gp-row' },
                h(Badge, { tone: 'warn' }, '无内置 3D 渲染器'),
                h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新扩展'))),
            h('div', { className: 'gp-banner info' },
              h('span', { className: 'gp-grow' }, '本面板只展示状态、时间河与世界模型，不含内置 3D 渲染器。3D / 具身 / 外部世界适配器可通过 POST /api/ext/world 接入（GET /api/extensions 列出全部钩子）；外部世界动作由维护层 AI 经 galaxy_ext_world 钩子执行（主 AI 零工具）。')),
            h('div', { className: 'gp-col' },
              h('h3', null, 'POST /api/ext/world'),
              h('p', { className: 'gp-muted gp-preline' }, 'kind=observation / state：提交外部观察或状态（写 world_observed，observation 可入世界观察）；kind=action + executed:false（默认）：经内置世界执行器并记账；kind=action + executed:true：适配器上报“已在外界执行”（只记账/观察，不改内置房间）。'),
              h('div', { className: 'gp-chips' },
                h('span', { className: 'gp-chip static' }, 'observation'),
                h('span', { className: 'gp-chip static' }, 'state'),
                h('span', { className: 'gp-chip static' }, 'action（execute / report）'))),
            h('div', { className: 'gp-col' },
              h('h3', null, `扩展钩子列表（${extHooks.length}）${exts ? '' : ' · 离线回退'}`),
              h('ul', { className: 'gp-list' }, extHooks.map((hook, index) => h('li', { key: `${hook.method || '?'}-${hook.path || index}`, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h(Badge, { tone: 'info' }, hook.method || '?'),
                  h('span', { className: 'gp-mono gp-grow' }, hook.path || '?'),
                  hook.name ? h('span', { className: 'gp-faint' }, hook.name) : null),
                hook.description ? h('p', { className: 'gp-muted' }, shortText(hook.description, 190)) : null,
                asArray(hook.kinds).length ? h('div', { className: 'gp-chips' }, asArray(hook.kinds).map((kind) => h('span', { key: kind, className: 'gp-chip static' }, kind))) : null)))),
            exts && exts.notes ? h('p', { className: 'gp-faint' }, shortText(exts.notes, 230)) : null))
        : null
      )
    }

    // -----------------------------------------------------------------------
    // Chat
    // -----------------------------------------------------------------------

    function ChatTab(props) {
      const { api, refreshTick, threadId, setThreadId } = props
      const [input, setInput] = useState('')
      const [roleName, setRoleName] = useState('')
      const [roleDetail, setRoleDetail] = useState('')
      const [roleplayMode, setRoleplayMode] = useState('auto')
      const [provider, setProvider] = useState('auto')
      const [busy, setBusy] = useState(false)
      const [result, setResult] = useState(null)
      const [chatError, setChatError] = useState('')
      const [notice, setNotice] = useState(null)
      const [roleBusy, setRoleBusy] = useState(false)

      const threadsPoll = usePolling(() => api('threads', { query: { limit: 50 } }), [refreshTick])
      const threadPoll = usePolling(async () => {
        if (!threadId) return null
        return api(`threads/${encodeURIComponent(threadId)}`, { query: { event_limit: 100 } })
      }, [threadId, refreshTick])

      const threads = asArray(threadsPoll.data && threadsPoll.data.threads)
      const detail = isObj(threadPoll.data) ? threadPoll.data : null
      const thread = detail && isObj(detail.thread) ? detail.thread : null
      const activeRole = detail && isObj(detail.active_role) ? detail.active_role : null
      const events = asArray(detail && detail.events)
      const messages = events.filter((event) => event && (event.topic === 'user_message' || event.topic === 'assistant_message'))

      const selectThread = (id) => {
        setThreadId(id || null)
        setResult(null)
        setChatError('')
        setNotice(null)
      }

      const newThread = () => selectThread(null)

      const send = async () => {
        const text = input.trim()
        if (!text || busy) return
        setBusy(true)
        setChatError('')
        setNotice(null)
        try {
          const body = { text, platform: 'web' }
          if (threadId) body.thread_id = threadId
          else body.title = 'DSH 面板对话'
          if (roleplayMode === 'on') body.roleplay = true
          else if (roleplayMode === 'off') body.roleplay = false
          if (provider !== 'auto') body.provider = provider
          if (roleName.trim()) {
            body.role = { name: roleName.trim() }
            if (roleDetail.trim()) body.role.detail = roleDetail.trim()
          }
          const response = await api('chat', { method: 'POST', body, timeoutMs: CHAT_TIMEOUT_MS })
          setResult(response)
          setInput('')
          if (response && response.thread_id && response.thread_id !== threadId) {
            setThreadId(response.thread_id)
          }
          threadsPoll.reload()
          threadPoll.reload()
        } catch (error) {
          setChatError(error && error.message ? error.message : String(error))
        } finally {
          setBusy(false)
        }
      }

      const clearRole = async () => {
        if (!threadId || roleBusy) return
        setRoleBusy(true)
        setNotice(null)
        try {
          await api(`threads/${encodeURIComponent(threadId)}/role`, { method: 'DELETE' })
          setNotice({ tone: 'ok', text: '已清除本线程的角色面具' })
          threadPoll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: `清除角色失败：${error.message || error}` })
        } finally {
          setRoleBusy(false)
        }
      }

      const onKeyDown = (event) => {
        if (event.key === 'Enter' && (event.ctrlKey || event.metaKey)) {
          event.preventDefault()
          void send()
        }
      }

      return h('div', { className: 'gp-tab' },
        h(PollBanner, { poll: threadsPoll, label: '读取线程' }),
        h(Notice, { notice }),
        h('div', { className: 'gp-chat' },
          h('aside', { className: 'gp-card tight' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '线程'),
              h('button', { type: 'button', className: `sm${threadId ? '' : ' primary'}`, onClick: newThread }, '＋ 新对话')),
            h('p', { className: 'gp-faint' }, '选择线程继续对话；「新对话」会在发送后由中枢创建线程。'),
            threads.length
              ? h('div', { className: 'gp-threads' }, threads.map((item) => h('div', {
                key: item.id, className: `gp-thread${threadId === item.id ? ' selected' : ''}`, role: 'button', tabIndex: 0,
                onClick: () => selectThread(item.id),
                onKeyDown: (event) => { if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); selectThread(item.id) } },
              },
                h('div', { className: 'gp-threadtitle' }, item.title || '未命名线程'),
                h('div', { className: 'gp-faint gp-mono' }, shortText(item.id || '', 26)),
                h('div', { className: 'gp-row', style: { gap: '4px', marginTop: '3px' } },
                  h(Badge, null, `${item.event_count === undefined ? '?' : item.event_count} 事件`),
                  item.active_role && item.active_role.name ? h(Badge, { tone: 'info' }, `角色 ${item.active_role.name}`) : null,
                  item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null))))
              : h('p', { className: 'gp-muted' }, '还没有线程。发送第一条消息即可创建。'),
            h('div', { className: 'gp-row' },
              h('button', { type: 'button', className: 'sm', onClick: () => { threadsPoll.reload(); if (threadId) threadPoll.reload() } }, '刷新线程'))),

          h('section', { className: 'gp-card gp-chatmain' },
            threadId
              ? (thread
                ? h('div', { className: 'gp-col' },
                  h('div', { className: 'gp-row between' },
                    h('div', { className: 'gp-col', style: { gap: '2px' } },
                      h('h2', null, thread.title || '未命名线程'),
                      h('span', { className: 'gp-faint gp-mono' }, `${thread.id}${thread.updated_at ? ` · 更新 ${fmtTime(thread.updated_at)}` : ''}`)),
                    h('div', { className: 'gp-row' },
                      activeRole && activeRole.name ? h(Badge, { tone: 'info' }, `角色：${activeRole.name}${activeRole.detail ? `（${shortText(activeRole.detail, 30)}）` : ''}`) : h(Badge, null, '无角色面具'),
                      activeRole && activeRole.name ? h('button', { type: 'button', className: 'sm danger', disabled: roleBusy, onClick: clearRole }, roleBusy ? '清除中…' : '清除角色') : null)))
                : null)
              : h('div', { className: 'gp-col' },
                h('h2', null, '新对话'),
                h('p', { className: 'gp-muted' }, '发送第一条消息后会在 Galaxy 中枢创建线程并映射到本面板；回复由中枢按人格、关系、世界和记忆生成，同时把动作/记忆/Outbox 记入账本。')),
            h(PollBanner, { poll: threadPoll, label: '读取线程详情' }),
            messages.length
              ? h('div', { className: 'gp-messages' }, messages.map((event) => {
                const isUser = event.topic === 'user_message'
                const payload = isObj(event.payload) ? event.payload : {}
                return h('div', { key: event.id || event.seq, className: `gp-msg ${isUser ? 'user' : 'assistant'}` },
                  h('div', { className: 'gp-msgmeta' },
                    h('span', null, isUser ? '用户' : 'Galaxy'),
                    h(Badge, { tone: event.roleplay ? 'info' : '' }, event.topic),
                    event.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                    h('span', { className: 'gp-grow' }),
                    h('span', null, fmtTime(event.occurred_at || event.known_at))),
                  h('div', { className: 'gp-msgtext' }, eventText(event) || '（无文本）'),
                  payload.error ? h('div', { className: 'gp-err' }, shortText(String(payload.error), 160)) : null)
              }))
              : (threadId && thread ? h('div', { className: 'gp-empty' }, '本线程还没有对话消息。') : null),
            result ? h('div', { className: 'gp-col' },
              h('div', { className: 'gp-row between' },
                h('h3', null, '本轮结果'),
                h('span', { className: 'gp-faint gp-mono' }, result.thread_id || '')),
              h('div', { className: 'gp-msg assistant' },
                h('div', { className: 'gp-msgmeta' },
                  h('span', null, 'Galaxy 回复'),
                  result.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                  result.role && result.role.name ? h(Badge, { tone: 'info' }, `角色 ${result.role.name}`) : null,
                  result.provider && result.provider.mode ? h(Badge, null, `${result.provider.mode}${result.provider.model ? `/${result.provider.model}` : ''}${result.provider.fallback ? ' 回退' : ''}`) : null,
                  result.provider && result.provider.latency_ms !== undefined ? h('span', { className: 'gp-faint' }, `${result.provider.latency_ms} ms`) : null),
                h('div', { className: 'gp-msgtext' }, String(result.speech || result.reply || '（无回复文本）'))),
              result.internal_notes ? h('details', { className: 'gp-details' },
                h('summary', null, '内部备注（internal_notes，不对外发送）'),
                h('div', { className: 'gp-detailsbody' }, h('p', { className: 'gp-muted gp-preline' }, String(result.internal_notes)))) : null,
              asArray(result.action_results).length ? h('div', { className: 'gp-col' },
                h('h3', null, `动作结果（${result.action_results.length}）`),
                h('ul', { className: 'gp-list' }, result.action_results.map((item, index) => h('li', { key: item.action_id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: item.ok === false ? 'err' : 'ok' }, item.status || (item.ok === false ? 'failed' : 'executed')),
                    item.simulated || item.roleplay ? h(Badge, { tone: 'info' }, '模拟/角色扮演') : null,
                    h('span', { className: 'gp-grow' }, `${item.intent || '?'}${item.target ? ` → ${item.target}` : ''}`),
                    item.action_id ? h('span', { className: 'gp-faint gp-mono' }, item.action_id) : null),
                  item.observation ? h('p', { className: 'gp-muted' }, shortText(item.observation, 200)) : null,
                  item.error ? h('p', { className: 'gp-err' }, shortText(item.error, 180)) : null)))) : null,
              asArray(result.memory_writes).length || asArray(result.memory_skipped).length ? h('div', { className: 'gp-col' },
                h('h3', null, '记忆'),
                asArray(result.memory_writes).length ? h('p', { className: 'gp-muted gp-preline' }, `写入：${result.memory_writes.map((item) => `${shortText(item.gist || '', 70)}${item.id ? ` [${item.id}]` : ''}`).join('；')}`) : null,
                asArray(result.memory_skipped).length ? h('p', { className: 'gp-faint gp-preline' }, `跳过：${result.memory_skipped.map((item) => `${shortText(item.gist || '', 50)}（${item.reason || '跳过'}）`).join('；')}`) : null) : null,
              asArray(result.outbox).length ? h('div', { className: 'gp-col' },
                h('h3', null, 'Outbox'),
                h('ul', { className: 'gp-list' }, result.outbox.map((item, index) => h('li', { key: item.id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: 'warn' }, item.status || 'pending'),
                    h('span', { className: 'gp-grow gp-mono' }, item.id || ''),
                    h('span', { className: 'gp-faint' }, item.target && typeof item.target === 'object' ? `${item.target.channel || '?'}→${item.target.to || '?'}` : '')),
                  h('p', { className: 'gp-muted' }, shortText(item.content || '', 160)))))) : null,
              asArray(result.citations).length ? h('p', { className: 'gp-muted' }, `引用：${result.citations.join('、')}`) : null,
              asArray(result.warnings).length ? h('div', { className: 'gp-banner warn' }, h('span', { className: 'gp-grow' }, `提示：${result.warnings.map((item) => shortText(String(item), 120)).join('；')}`)) : null,
              result.prompt && result.prompt.hash ? h('p', { className: 'gp-faint gp-mono' }, `prompt ${result.prompt.hash}${result.prompt.chars ? ` · ${result.prompt.chars} 字` : ''}${result.prompt.estimated_tokens ? ` · ~${result.prompt.estimated_tokens} tokens` : ''}`) : null) : null,

            chatError ? h('div', { className: 'gp-banner err', role: 'alert' }, h('span', { className: 'gp-grow' }, `发送失败：${chatError}`)) : null,

            h('div', { className: 'gp-composer' },
              h('textarea', {
                value: input, placeholder: threadId ? '对 Galaxy 说点什么…（Ctrl+Enter 发送）' : '新对话：对 Galaxy 说点什么…（Ctrl+Enter 发送）',
                rows: 3, disabled: busy, onChange: (event) => setInput(event.target.value), onKeyDown,
              }),
              h('div', { className: 'gp-row between' },
                h('div', { className: 'gp-row' },
                  h('button', { type: 'button', className: 'primary', disabled: busy || !input.trim(), onClick: () => void send() }, busy ? 'Galaxy 思考中…' : '发送'),
                  h('span', { className: 'gp-faint' }, busy ? '等待中枢生成并执行动作…' : 'Ctrl+Enter 发送')),
                h('span', { className: 'gp-faint' }, threadId ? `当前线程 ${shortText(threadId, 24)}` : '将新建线程')),
              h('details', { className: 'gp-details' },
                h('summary', null, `角色扮演与生成设置（${roleplayMode === 'auto' ? '自动判断' : roleplayMode === 'on' ? '强制开启' : '强制关闭'}${roleName.trim() ? ` · 角色 ${roleName.trim()}` : ' · 未设角色'} · ${provider}）`),
                h('div', { className: 'gp-detailsbody' },
                  h('div', { className: 'gp-formrow' },
                    h(Field, { label: '角色名（短时面具，可留空）', grow: true },
                      h('input', { value: roleName, placeholder: '例如：深夜电台主播', onChange: (event) => setRoleName(event.target.value) })),
                    h(Field, { label: '角色设定（可选）', grow: true },
                      h('input', { value: roleDetail, placeholder: '语气、背景或说话习惯', onChange: (event) => setRoleDetail(event.target.value) })),
                    h(Field, { label: '角色扮演' },
                      h('select', { value: roleplayMode, onChange: (event) => setRoleplayMode(event.target.value) },
                        h('option', { value: 'auto' }, '自动判断'),
                        h('option', { value: 'on' }, '开启'),
                        h('option', { value: 'off' }, '关闭'))),
                    h(Field, { label: '生成通道' },
                      h('select', { value: provider, onChange: (event) => setProvider(event.target.value) },
                        h('option', { value: 'auto' }, 'auto'),
                        h('option', { value: 'mock' }, 'mock（不联网）'),
                        h('option', { value: 'upstream' }, 'upstream'),
                        h('option', { value: 'local' }, 'local')))),
                  h('p', { className: 'gp-faint' }, '角色名会作为短时面具传给中枢（不写核心人格）；角色扮演动作只模拟、不改世界；长期角色请到「人格」页提升。选中线程后可通过「清除角色」移除线程当前面具。')))))
        ))
    }

    // -----------------------------------------------------------------------
    // Persona
    // -----------------------------------------------------------------------

    function PersonaTab(props) {
      const { api, refreshTick, threadId } = props
      const poll = usePolling(() => api('persona', { query: { history_limit: 30, proposal_status: 'all', proposal_limit: 50 } }), [refreshTick])
      const data = isObj(poll.data) ? poll.data : null
      const [busy, setBusy] = useState('')
      const [notice, setNotice] = useState(null)
      const [editGroup, setEditGroup] = useState('temperament')
      const [editField, setEditField] = useState('mood')
      const [editValue, setEditValue] = useState('0.0')
      const [editReason, setEditReason] = useState('')
      const [editMode, setEditMode] = useState('user_edit')
      const [editConfirmed, setEditConfirmed] = useState(false)
      const [promoteName, setPromoteName] = useState('')
      const [promoteDetail, setPromoteDetail] = useState('')
      const [promoteCue, setPromoteCue] = useState('')
      const [promoteReason, setPromoteReason] = useState('')
      const [promoteConfirmed, setPromoteConfirmed] = useState(false)

      const fields = PERSONA_FIELDS[editGroup] || []
      const fieldHint = PERSONA_FIELD_HINTS[`${editGroup}.${editField}`] || (editGroup === 'core' ? '按字段类型填写' : '数字字段填数字；数组用逗号/换行分隔；对象填 JSON')
      const fieldValue = (group, field) => {
        const groups = data && data.profile && isObj(data.profile.groups) ? data.profile.groups : {}
        const g = isObj(groups[group]) ? groups[group] : {}
        return g[field]
      }

      const run = async (key, fn, okMessage) => {
        if (busy) return
        setBusy(key)
        setNotice(null)
        try {
          const response = await fn()
          setNotice({ tone: 'ok', text: typeof okMessage === 'function' ? okMessage(response) : okMessage })
          poll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: error && error.message ? error.message : String(error) })
        } finally {
          setBusy('')
        }
      }

      const confirmProposal = (proposal, approved) => {
        const id = proposal && proposal.id
        if (!id) return
        return run(`confirm:${id}`, async () => api('persona/confirm', { method: 'POST', body: { proposal_id: id, approved } }),
          (response) => (approved
            ? `提案 ${id} 已通过${response && response.version !== undefined ? `（人格 v${response.version}）` : ''}`
            : `提案 ${id} 已驳回`))
      }

      const rollback = (version) => {
        if (version === undefined || version === null) return
        const confirmed = typeof window !== 'undefined' && typeof window.confirm === 'function'
          ? window.confirm(`确认把人格回滚到版本 v${version}？当前版本会生成一条新的回滚历史。`)
          : true
        if (!confirmed) return
        return run(`rollback:${version}`, async () => api('persona/rollback', { method: 'POST', body: { version, reason: 'panel rollback' } }),
          (response) => `已回滚到 v${response && response.restored_from !== undefined ? response.restored_from : version}（新版本 v${response && response.version !== undefined ? response.version : '?'}）`)
      }

      const submitEdit = (kind) => {
        if (busy) return
        let value
        try {
          value = parsePersonaValue(editGroup, editField, editValue)
        } catch (error) {
          setNotice({ tone: 'err', text: error.message || String(error) })
          return
        }
        const base = {
          group: editGroup,
          field: editField,
          reason: editReason.trim() || undefined,
          mode: editMode,
          thread_id: threadId || undefined,
        }
        if (kind === 'propose') {
          void run('propose', async () => api('persona/propose', { method: 'POST', body: { ...base, value } }),
            (response) => `已提交提案 ${response && response.proposal_id ? response.proposal_id : ''}：${editGroup}.${editField}（待用户确认）`)
        } else {
          void run('update', async () => api('persona/update', { method: 'POST', body: { ...base, value, confirmed: editConfirmed === true ? true : undefined } }),
            (response) => (response && response.needs_confirmation
              ? `已创建待确认提案 ${response.proposal_id || ''}：${editGroup}.${editField}（core 字段需确认后生效）`
              : `已更新 ${editGroup}.${editField}${response && response.version !== undefined ? `（人格 v${response.version}）` : ''}`))
        }
      }

      const submitPromote = () => {
        const name = promoteName.trim()
        if (!name) {
          setNotice({ tone: 'err', text: '请填写长期角色名' })
          return
        }
        void run('promote', async () => api('persona/promote-role', {
          method: 'POST',
          body: {
            name,
            detail: promoteDetail.trim() || undefined,
            cue: promoteCue.trim() || undefined,
            reason: promoteReason.trim() || undefined,
            thread_id: threadId || undefined,
            confirmed: promoteConfirmed === true ? true : undefined,
          },
        }), (response) => {
          if (response && response.needs_confirmation) return `已创建长期角色提案 ${response.role_id || name}（待确认；确认后写入核心身份）`
          return `长期角色已激活：${name}（${response && response.role_id ? response.role_id : '?'}）`
        })
      }

      const profile = data && isObj(data.profile) ? data.profile : {}
      const groups = (() => { if (isObj(profile.groups)) return profile.groups; const parsed = safeJsonParse(profile.groups || '', null); return isObj(parsed) ? parsed : {} })()
      const core = groups.core && isObj(groups.core) ? groups.core : {}
      const proposals = asArray(data && data.proposals)
      const pending = proposals.filter((item) => !item.status || item.status === 'pending')
      const resolved = proposals.filter((item) => item.status && item.status !== 'pending').slice(0, 8)
      const roles = asArray(data && data.persistent_roles)
      const history = asArray(data && data.history)

      return h('div', { className: 'gp-tab' },
        h(PollBanner, { poll, label: '读取人格' }),
        h(Notice, { notice }),
        !data && poll.loading ? h(Empty, null, '正在读取人格档案…') : null,
        data ? h(React.Fragment, null,
          h('div', { className: 'gp-grid wide' },
            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-row between' },
                h('h2', null, '人格档案'),
                h('span', { className: 'gp-badge info' }, `v${profile.version === undefined ? '?' : profile.version}`)),
              h('div', { className: 'gp-row', style: { alignItems: 'baseline' } },
                h('span', { style: { fontSize: '18px', fontWeight: 650 } }, core.identity || profile.identity || '未知')),
              h(KeyValue, { rows: [
                ['digest', shortText(profile.digest || '—', 20)],
                ['更新时间', fmtTime(profile.updated_at)],
                ['更新者', profile.updated_by || '—'],
                ['待确认提案', String(pending.length)],
                ['持久角色', String(roles.length)],
              ] }),
              h('div', { className: 'gp-col' },
                h('h3', null, 'core（受保护，改动需提案 + 确认）'),
                h('p', { className: 'gp-muted gp-preline' }, `身份：${valueText(core.identity, 120)}`),
                h('p', { className: 'gp-muted gp-preline' }, `价值观：${valueText(core.values, 240)}`),
                h('p', { className: 'gp-muted gp-preline' }, `边界：${valueText(core.boundaries, 240)}`))),
            h('section', { className: 'gp-card' },
              h('h2', null, '其余 8 组'),
              PERSONA_GROUPS.filter((group) => group !== 'core').map((group) => {
                const values = isObj(groups[group]) ? groups[group] : {}
                const entries = Object.keys(values)
                if (!entries.length) return null
                return h('div', { key: group, className: 'gp-col', style: { gap: '1px' } },
                  h('span', { className: 'gp-faint gp-mono' }, group),
                  h('p', { className: 'gp-muted gp-preline' }, entries.map((key) => `${key}=${valueText(values[key], 40)}`).join('；')))
              }),
              h('p', { className: 'gp-faint' }, '非 core 更新立即生效（数值按 plasticity 缩放）；core 变更始终先生成提案。'))),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, `待确认提案（${pending.length}）`),
              h('span', { className: 'gp-faint' }, '仅在用户明确同意后通过；驳回不改人格')),
            pending.length
              ? h('ul', { className: 'gp-list' }, pending.map((proposal) => {
                const id = proposal.id || '?'
                const busyThis = busy === `confirm:${id}`
                return h('li', { key: id, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-mono' }, id),
                    h(Badge, { tone: 'warn' }, proposal.status || 'pending'),
                    h('span', { className: 'gp-grow' }, `${proposal.group || proposal.group_name || '?'}.${proposal.field || '?'}`),
                    proposal.mode ? h(Badge, null, proposal.mode) : null),
                  h('p', { className: 'gp-preline' }, `${shortText(valueText(proposal.old_value !== undefined ? proposal.old_value : proposal.old, 140), 90)} → ${shortText(valueText(proposal.new_value !== undefined ? proposal.new_value : proposal.new, 240), 160)}`),
                  proposal.reason ? h('p', { className: 'gp-muted' }, `理由：${shortText(proposal.reason, 200)}`) : null,
                  h('div', { className: 'gp-row' },
                    h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy), onClick: () => void confirmProposal(proposal, true) }, busyThis ? '处理中…' : '通过提案'),
                    h('button', { type: 'button', className: 'danger sm', disabled: Boolean(busy), onClick: () => void confirmProposal(proposal, false) }, '驳回提案')))
              }))
              : h('p', { className: 'gp-muted' }, '没有待确认提案。'),
            resolved.length ? h('div', { className: 'gp-col' },
              h('h3', null, '最近已处理提案'),
              h('ul', { className: 'gp-list' }, resolved.map((proposal, index) => h('li', { key: proposal.id || `resolved-${index}`, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h('span', { className: 'gp-mono' }, proposal.id || '?'),
                  h(Badge, { tone: statusTone(proposal.status) }, proposal.status || '?'),
                  h('span', { className: 'gp-grow gp-muted' }, `${proposal.group || proposal.group_name || '?'}.${proposal.field || '?'}`),
                  h('span', { className: 'gp-faint' }, fmtTime(proposal.resolved_at || proposal.created_at))))))) : null),

          h('div', { className: 'gp-grid wide' },
            h('section', { className: 'gp-card' },
              h('h2', null, '提交提案 / 直接更新'),
              h('p', { className: 'gp-muted' }, '「提交提案」始终只创建待确认提案；「直接更新」对非 core 立即生效，对 core 在未勾选确认时只创建提案。'),
              h('div', { className: 'gp-form' },
                h('div', { className: 'gp-formrow' },
                  h(Field, { label: '组', grow: true },
                    h('select', { value: editGroup, onChange: (event) => { const group = event.target.value; setEditGroup(group); const nextFields = PERSONA_FIELDS[group] || []; setEditField(nextFields[0] || ''); setEditConfirmed(false) } },
                      PERSONA_GROUPS.map((group) => h('option', { key: group, value: group }, group)))),
                  h(Field, { label: '字段', grow: true },
                    h('select', { value: editField, onChange: (event) => setEditField(event.target.value) },
                      fields.map((field) => h('option', { key: field, value: field }, field)))),
                  h(Field, { label: '来源 mode', grow: true },
                    h('select', { value: editMode, onChange: (event) => setEditMode(event.target.value) },
                      h('option', { value: 'user_edit' }, 'user_edit'),
                      h('option', { value: 'feedback' }, 'feedback'),
                      h('option', { value: 'reflection' }, 'reflection'),
                      h('option', { value: 'relationship' }, 'relationship'),
                      h('option', { value: 'long_term_role' }, 'long_term_role')))),
                h(Field, { label: `新值（当前：${valueText(fieldValue(editGroup, editField), 80)}）`, hint: fieldHint },
                  h('textarea', { value: editValue, rows: 2, onChange: (event) => setEditValue(event.target.value) })),
                h('div', { className: 'gp-formrow' },
                  h(Field, { label: '理由（可选）', grow: true },
                    h('input', { value: editReason, placeholder: '为什么这样改', onChange: (event) => setEditReason(event.target.value) })),
                  editGroup === 'core' ? h(Check, { checked: editConfirmed, onChange: setEditConfirmed }, '用户已明确同意（仅「直接更新」生效）') : null),
                h('div', { className: 'gp-row' },
                  h('button', { type: 'button', className: 'primary', disabled: Boolean(busy), onClick: () => submitEdit('propose') }, busy === 'propose' ? '提交中…' : '提交提案'),
                  h('button', { type: 'button', disabled: Boolean(busy), onClick: () => submitEdit('update') }, busy === 'update' ? '更新中…' : '直接更新'),
                  h('span', { className: 'gp-faint' }, editGroup === 'core' ? 'core 字段：提案 + 确认才生效' : '非 core 字段：直接更新立即生效')))),
            h('section', { className: 'gp-card' },
              h('h2', null, '持久角色与长期角色提升'),
              roles.length
                ? h('ul', { className: 'gp-list' }, roles.map((role, index) => {
                  const info = isObj(role.role) ? role.role : (isObj(role.role_json) ? role.role_json : role)
                  return h('li', { key: role.id || info.id || index, className: 'gp-item' },
                    h('div', { className: 'gp-itemhead' },
                      h('strong', null, info.name || role.name || '?'),
                      h(Badge, { tone: statusTone(role.status) }, role.status || 'active'),
                      role.id ? h('span', { className: 'gp-faint gp-mono' }, role.id) : null),
                    info.detail || role.detail ? h('p', { className: 'gp-muted' }, shortText(info.detail || role.detail, 160)) : null,
                    info.cue || role.cue ? h('p', { className: 'gp-faint' }, `触发线索：${shortText(info.cue || role.cue, 100)}`) : null)
                }))
                : h('p', { className: 'gp-muted' }, '还没有持久角色。'),
              h('div', { className: 'gp-form' },
                h('div', { className: 'gp-formrow' },
                  h(Field, { label: '角色名', grow: true }, h('input', { value: promoteName, placeholder: '例如：长期写作搭档', onChange: (event) => setPromoteName(event.target.value) })),
                  h(Field, { label: '触发线索（可选）', grow: true }, h('input', { value: promoteCue, placeholder: '写作/改稿时', onChange: (event) => setPromoteCue(event.target.value) }))),
                h(Field, { label: '角色设定（可选）' }, h('input', { value: promoteDetail, placeholder: '职责、口吻、边界', onChange: (event) => setPromoteDetail(event.target.value) })),
                h(Field, { label: '提升理由（可选）' }, h('input', { value: promoteReason, placeholder: '为什么值得写进核心身份', onChange: (event) => setPromoteReason(event.target.value) })),
                h(Check, { checked: promoteConfirmed, onChange: setPromoteConfirmed }, '用户已明确确认：立即提升并写入核心身份（不勾选只创建待确认提案）'),
                h('div', { className: 'gp-row' },
                  h('button', { type: 'button', className: 'primary', disabled: Boolean(busy), onClick: submitPromote }, busy === 'promote' ? '提交中…' : promoteConfirmed ? '提升并写入核心' : '创建长期角色提案'),
                  h('span', { className: 'gp-faint' }, '长期角色影响 core.identity；短时扮演请用「对话」页的角色名'))))),

          h('section', { className: 'gp-card' },
            h('h2', null, `人格历史（${history.length}）`),
            history.length
              ? h('ul', { className: 'gp-list gp-scroll' }, history.map((item, index) => {
                const version = item.version
                const isCurrent = version !== undefined && version === profile.version
                return h('li', { key: `${version}-${index}`, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: isCurrent ? 'info' : '' }, `v${version === undefined ? '?' : version}`),
                    h('span', { className: 'gp-grow' }, `${item.group || item.group_name || '?'}.${item.field || '?'}`),
                    h('span', { className: 'gp-faint' }, fmtTime(item.changed_at || item.created_at)),
                    !isCurrent && version !== undefined ? h('button', {
                      type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => void rollback(version),
                    }, busy === `rollback:${version}` ? '回滚中…' : '回滚到此版本') : null),
                  h('p', { className: 'gp-muted' }, `${shortText(valueText(item.old_value, 80), 60)} → ${shortText(valueText(item.new_value, 120), 90)}${item.reason ? `；${shortText(item.reason, 80)}` : ''}${item.changed_by ? `；by ${item.changed_by}` : ''}`))
              }))
              : h('p', { className: 'gp-muted' }, '还没有人格历史。'))
        ) : null)
    }

    // -----------------------------------------------------------------------
    // Events
    // -----------------------------------------------------------------------

    function EventsTab(props) {
      const { api, refreshTick, filters, onApplyFilters, selectedEventId, onSelectEvent, openCue } = props
      const [draft, setDraft] = useState(filters)
      useEffect(() => { setDraft(filters) }, [filters])
      const activeFilters = filters || DEFAULT_EVENT_FILTERS

      const poll = usePolling(async () => {
        const query = { limit: activeFilters.limit || 100 }
        if (activeFilters.category) query.category = activeFilters.category
        if (activeFilters.topic.trim()) query.topic = activeFilters.topic.trim()
        if (activeFilters.q.trim()) query.q = activeFilters.q.trim()
        if (activeFilters.thread.trim()) query.thread_id = activeFilters.thread.trim()
        return api('events', { query })
      }, [refreshTick, activeFilters.category, activeFilters.topic, activeFilters.q, activeFilters.thread, activeFilters.limit])

      const events = asArray(poll.data && poll.data.events)
      const selected = useMemo(() => {
        if (selectedEventId) {
          const hit = events.find((event) => event && event.id === selectedEventId)
          if (hit) return hit
        }
        return null
      }, [events, selectedEventId])

      const applyDraft = (event) => {
        if (event) event.preventDefault()
        onApplyFilters({ ...DEFAULT_EVENT_FILTERS, ...draft, limit: Number(draft.limit) || 100 })
      }
      const reset = () => {
        setDraft({ ...DEFAULT_EVENT_FILTERS })
        onApplyFilters({ ...DEFAULT_EVENT_FILTERS })
        onSelectEvent(null)
      }
      const searchCue = (cue) => {
        const next = { ...DEFAULT_EVENT_FILTERS, q: cue }
        setDraft(next)
        onApplyFilters(next)
        onSelectEvent(null)
      }

      return h('div', { className: 'gp-tab' },
        h('form', { className: 'gp-card tight gp-form', onSubmit: applyDraft },
          h('div', { className: 'gp-formrow' },
            h(Field, { label: '分类 category' },
              h('select', { value: draft.category || '', onChange: (event) => setDraft({ ...draft, category: event.target.value }) },
                h('option', { value: '' }, '全部'),
                EVENT_CATEGORIES.map((category) => h('option', { key: category, value: category }, category)))),
            h(Field, { label: 'topic（支持前缀 *）', grow: true },
              h('input', { value: draft.topic || '', placeholder: '如 persona_* / world_action', onChange: (event) => setDraft({ ...draft, topic: event.target.value }) })),
            h(Field, { label: '关键词 q', grow: true },
              h('input', { value: draft.q || '', placeholder: '搜索 topic 与 payload JSON', onChange: (event) => setDraft({ ...draft, q: event.target.value }) })),
            h(Field, { label: '线程 thread_id', grow: true },
              h('input', { value: draft.thread || '', placeholder: 'thr_...', onChange: (event) => setDraft({ ...draft, thread: event.target.value }) })),
            h(Field, { label: 'limit' },
              h('input', { type: 'number', min: 1, max: 500, value: draft.limit || 100, style: { width: '76px' }, onChange: (event) => setDraft({ ...draft, limit: event.target.value }) })),
            h('button', { type: 'submit', className: 'primary' }, '查询'),
            h('button', { type: 'button', onClick: reset }, '重置')),
          h('div', { className: 'gp-row' },
            h('span', { className: 'gp-faint' }, poll.data ? `共 ${poll.data.total === undefined ? events.length : poll.data.total} 条${poll.data.has_more ? '（还有更多，可缩小范围）' : ''} · 显示 ${events.length} 条 · 更新于 ${fmtClock(poll.syncedAt)}` : '加载中…'),
            activeFilters.q ? h('button', { type: 'button', className: 'sm ghost', onClick: () => onApplyFilters({ ...DEFAULT_EVENT_FILTERS }) }, `清除关键词：${shortText(activeFilters.q, 24)}`) : null)),
        h(PollBanner, { poll, label: '读取事件' }),
        h('div', { className: 'gp-split' },
          h('section', { className: 'gp-card tight' },
            events.length
              ? h('div', { className: 'gp-events' }, events.map((event) => {
                const id = event.id || `${event.seq}`
                const isSel = selectedEventId === id
                return h('div', {
                  key: id, className: `gp-item clickable${isSel ? ' selected' : ''}`, role: 'button', tabIndex: 0,
                  onClick: () => onSelectEvent(id),
                  onKeyDown: (ev) => { if (ev.key === 'Enter' || ev.key === ' ') { ev.preventDefault(); onSelectEvent(id) } },
                },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-faint gp-mono' }, `#${event.seq === undefined ? '?' : event.seq}`),
                    h(Badge, { tone: event.roleplay ? 'info' : '' }, event.topic || '?'),
                    h('span', { className: 'gp-grow' }),
                    h('span', { className: 'gp-faint' }, fmtClock(event.occurred_at || event.known_at))),
                  h('p', { className: 'gp-muted' }, payloadPreview(event, 120)),
                  h('div', { className: 'gp-row', style: { gap: '4px' } },
                    event.thread_id ? h('span', { className: 'gp-faint gp-mono' }, shortText(event.thread_id, 22)) : null,
                    event.producer ? h('span', { className: 'gp-faint' }, event.producer) : null,
                    asArray(event.cues).slice(0, 4).map((cue) => h('button', {
                      key: `cue-${cue}`, type: 'button', className: 'gp-chip', onClick: (ev) => { ev.stopPropagation(); searchCue(cue) },
                    }, cue)),
                    event.status ? h(Badge, { tone: statusTone(event.status) }, event.status) : null))
              }))
              : h(Empty, null, poll.loading ? '正在读取事件…' : '没有符合条件的事件。可放宽筛选或点击「重置」。')),
          h('section', { className: 'gp-card' },
            selected
              ? h(React.Fragment, null,
                h('div', { className: 'gp-row between' },
                  h('h2', null, '事件详情'),
                  h('button', { type: 'button', className: 'sm ghost', onClick: () => onSelectEvent(null) }, '关闭详情')),
                h('div', { className: 'gp-row' },
                  h(Badge, { tone: eventTone(selected) }, selected.topic || '?'),
                  h('span', { className: 'gp-mono gp-faint' }, selected.id || ''),
                  selected.roleplay ? h(Badge, { tone: 'info' }, 'roleplay') : null,
                  h('span', { className: 'gp-faint gp-grow', style: { textAlign: 'right' } }, fmtTime(selected.occurred_at || selected.known_at))),
                h(KeyValue, { rows: [
                  ['seq', selected.seq === undefined ? '—' : String(selected.seq)],
                  ['producer', selected.producer || '—'],
                  ['thread_id', selected.thread_id || '—'],
                  ['status', selected.status || '—'],
                  ['cues', asArray(selected.cues).length ? selected.cues.join('、') : '—'],
                  ['parent / correlation', [selected.parent_event_id, selected.correlation_id].filter(Boolean).join(' / ') || '—'],
                  ['idempotency_key', selected.idempotency_key || '—'],
                  ['evidence', asArray(selected.evidence).length ? valueText(selected.evidence, 160) : '—'],
                ] }),
                eventText(selected) ? h('div', { className: 'gp-col' },
                  h('h3', null, '文本内容'),
                  h('div', { className: 'gp-msg ' + (selected.topic === 'user_message' ? 'user' : selected.topic === 'assistant_message' ? 'assistant' : '') },
                    h('div', { className: 'gp-msgtext' }, eventText(selected)))) : null,
                h('div', { className: 'gp-col' },
                  h('h3', null, 'payload'),
                  h(JsonPre, { value: isObj(selected.payload) ? selected.payload : selected.payload || {}, tall: false })),
                h('details', { className: 'gp-details' },
                  h('summary', null, '完整事件 JSON（含信封字段）'),
                  h('div', { className: 'gp-detailsbody' }, h(JsonPre, { value: selected, tall: true }))))
              : h(React.Fragment, null,
                h('h2', null, '事件详情'),
                h('p', { className: 'gp-muted' }, selectedEventId ? '所选事件不在当前筛选结果中（可能被筛选条件排除或超出 limit）。可点击「重置」或清除关键词后重试。' : '点击左侧任意事件查看完整 payload 与信封字段。事件日志是中枢的唯一事实源：对话、人格、记忆、世界动作、Outbox、本地作业都会在这里留下记录。'),
                selectedEventId ? h('button', { type: 'button', className: 'sm', onClick: () => { reset() } }, '重置筛选并清除选择') : null)))
        )
    }

    function eventTone(event) {
      const topic = String(event && event.topic || '')
      if (/failed|rejected|error/.test(topic)) return 'err'
      if (/persona_|role_/.test(topic)) return 'info'
      if (/memory_/.test(topic)) return 'info'
      if (/world_/.test(topic)) return 'warn'
      if (/outbox_/.test(topic)) return 'warn'
      return ''
    }

    // -----------------------------------------------------------------------
    // Cues
    // -----------------------------------------------------------------------

    function CuesTab(props) {
      const { api, refreshTick, openCue } = props
      const poll = usePolling(() => api('cues', { query: { limit: 120 } }), [refreshTick])
      const [filter, setFilter] = useState('')
      const [hideNested, setHideNested] = useState(true)
      const [sortBy, setSortBy] = useState('count')
      const [limit, setLimit] = useState(36)
      const cues = asArray(poll.data && poll.data.cues)
      const q = filter.trim().toLowerCase()
      const sorted = [...cues].sort((a, b) => {
        if (sortBy === 'time') return String(b.last_at || '').localeCompare(String(a.last_at || ''))
        return (Number(b.count) || 0) - (Number(a.count) || 0) || String(a.cue || '').localeCompare(String(b.cue || ''))
      })
      const filtered = sorted.filter((cue) => {
        const name = String(cue.cue || '').trim()
        if (!name || name.length < 2) return false
        if (q) return name.toLowerCase().includes(q) || asArray(cue.threads).join(' ').toLowerCase().includes(q)
        // Default tidy view: hide short fragments already contained in a longer cue.
        if (hideNested) {
          for (const other of sorted) {
            const oname = String(other.cue || '').trim()
            if (oname.length > name.length && oname.includes(name)) return false
          }
        }
        return true
      })
      const shown = filtered.slice(0, limit)
      return h('div', { className: 'gp-tab' },
        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', null,
              h('div', { className: 'gp-cardtitle' }, `线索索引（共 ${cues.length} 个，当前显示 ${shown.length} 个）`),
              h('p', { className: 'gp-subtle' }, '从真实对话与记忆事件中自动提取的高频检索词。首次安装为空；随你使用逐步积累，不是预置标签，也不等于事实。')),
            h('div', { className: 'gp-row' },
              h('input', { value: filter, placeholder: '搜索线索词…', onChange: (event) => { setFilter(event.target.value); setLimit(36) }, style: { minWidth: '180px' } }),
              h('select', { value: sortBy, onChange: (event) => setSortBy(event.target.value) },
                h('option', { value: 'count' }, '按频次排序'),
                h('option', { value: 'time' }, '按最近活跃')),
              h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新'))),
          h('div', { className: 'gp-row' },
            h(Check, { checked: hideNested && !q, onChange: setHideNested }, '隐藏被更长线索包含的碎片词（如「介绍自」）'),
            h('span', { className: 'gp-faint' }, '搜索时自动显示全部匹配项'))),
        h(PollBanner, { poll, label: '读取线索' }),
        shown.length
          ? h(React.Fragment, null,
            h('div', { className: 'gp-card' },
              h('div', { className: 'gp-cuewall' }, shown.map((cue, index) => {
                const name = cue.cue || '?'
                return h('button', {
                  key: `${name}-${index}`, type: 'button', className: 'gp-cuepill',
                  title: `${cue.count || 0} 次出现 · 最近 ${fmtTime(cue.last_at)} · 点击检索相关事件`,
                  onClick: () => openCue(name),
                }, h('b', null, name), h('span', null, cue.count || 1))
              }))),
            filtered.length > shown.length ? h('div', { className: 'gp-row end' },
              h('button', { type: 'button', className: 'sm', onClick: () => setLimit(limit + 48) }, `显示更多（还有 ${filtered.length - shown.length} 个）`)) : null)
          : h('section', { className: 'gp-card' },
            h(Empty, null, poll.loading ? '正在读取线索…' : (cues.length ? '没有匹配的线索词（可关闭上方碎片过滤试试）。' : '当前还没有任何线索。开始第一段对话后，系统会从这里逐步提取检索线索。'))),
        h('p', { className: 'gp-faint' }, '点击任意线索可跳转到相关事件。线索只用于检索候选与话题关联；跨线程记忆仍需显式允许。'))
    }

    // -----------------------------------------------------------------------
    // World
    // -----------------------------------------------------------------------

    function WorldTab(props) {
      const { api, refreshTick, threadId } = props
      const poll = usePolling(async () => {
        const world = await api('world')
        let environment = null
        try {
          const env = await api('environment')
          if (isObj(env)) environment = env
        } catch { /* older Hub without /api/environment */ }
        // /api/world now carries phone summary + messages; fall back to /api/phone for older Hubs.
        if (world && !isObj(world.phone)) {
          try {
            const phone = await api('phone', { query: { thread_id: threadId || undefined } })
            if (isObj(phone)) return { ...world, phone, environment }
          } catch { /* keep the world payload */ }
        }
        return { ...world, environment }
      }, [refreshTick, threadId])
      const data = isObj(poll.data) ? poll.data : null
      const [intent, setIntent] = useState('look')
      const [target, setTarget] = useState('')
      const [paramsText, setParamsText] = useState('{}')
      const [roleplay, setRoleplay] = useState(false)
      const [busy, setBusy] = useState(false)
      const [actResult, setActResult] = useState(null)
      const [actError, setActError] = useState('')

      const objects = asArray(data && data.objects)
      const containers = asArray(data && data.containers)
      const observations = asArray(data && data.observations)
      const selfState = data && isObj(data.self_state) ? data.self_state : null
      const scene = data && data.scene && isObj(data.scene) ? data.scene : null
      const phone = data && isObj(data.phone) ? data.phone : null
      const environment = data && isObj(data.environment) ? data.environment : null
      const envPos = environment && isObj(environment.position) ? environment.position : {}
      const envFixed = environment && isObj(environment.fixed) ? environment.fixed : {}
      const envDyn = environment && isObj(environment.dynamic) ? environment.dynamic : {}
      const envBody = envDyn && isObj(envDyn.body) ? envDyn.body : {}
      const envPhone = envDyn && isObj(envDyn.phone) ? envDyn.phone : {}
      const envTime = environment && isObj(environment.time) ? environment.time : {}
      const envWeather = environment && isObj(environment.weather) ? environment.weather : {}
      const envSleep = environment && isObj(environment.sleep) ? environment.sleep : {}
      const envToday = environment && isObj(environment.today) ? environment.today : {}
      const phoneHeld = Boolean(phone && phone.held === true)
      const phoneState = phone && isObj(phone.state) ? phone.state : {}
      const phoneMessages = asArray(phone && phone.messages)
      const objectNames = {}
      for (const object of objects) if (object && object.id) objectNames[object.id] = object.name || object.id
      const containerLabels = { fridge: '冰箱', pot: '锅' }
      const containerName = (container) => (container && (container.name || objectNames[container.id] || containerLabels[container.id] || container.id)) || '?'
      const PHONE_PRESETS = [
        { label: '拿手机（take phone）', intent: 'take', target: 'phone', params: '{}' },
        { label: '看手机（phone_look）', intent: 'phone_look', target: 'phone', params: '{}' },
        { label: '回消息（phone_reply）', intent: 'phone_reply', target: 'phone', params: '{"content":"","message_id":""}' },
        { label: '放回书桌（put phone）', intent: 'put', target: 'phone', params: '{"container":"desk"}' },
      ]
      const applyPreset = (preset) => {
        setIntent(preset.intent)
        setTarget(preset.target)
        setParamsText(preset.params)
        setActError('')
        setActResult(null)
      }

      const submit = async (event) => {
        if (event) event.preventDefault()
        if (busy) return
        const actIntent = intent.trim()
        if (!actIntent) {
          setActError('请填写 intent')
          return
        }
        let params
        try {
          params = paramsText.trim() ? JSON.parse(paramsText) : undefined
          if (params !== undefined && !isObj(params)) throw new Error('params 需为 JSON 对象')
        } catch (error) {
          setActError(`params 解析失败：${error.message || error}`)
          return
        }
        setBusy(true)
        setActError('')
        setActResult(null)
        try {
          const body = { intent: actIntent }
          if (target.trim()) body.target = target.trim()
          if (params) body.params = params
          if (roleplay) body.roleplay = true
          if (threadId) body.thread_id = threadId
          const response = await api('world/act', { method: 'POST', body })
          setActResult(response)
          poll.reload()
        } catch (error) {
          setActError(error && error.message ? error.message : String(error))
        } finally {
          setBusy(false)
        }
      }

      return h('div', { className: 'gp-tab' },
        h(PollBanner, { poll, label: '读取世界' }),
        data ? h(React.Fragment, null,
          h('div', { className: 'gp-grid wide' },
            h('section', { className: 'gp-card' },
              h('h2', null, '场景'),
              scene
                ? h(React.Fragment, null,
                  h('div', { className: 'gp-row', style: { alignItems: 'baseline' } },
                    h('strong', { style: { fontSize: '16px' } }, scene.name || scene.id || '?'),
                    h('span', { className: 'gp-faint gp-mono' }, scene.id || '')),
                  scene.description ? h('p', { className: 'gp-muted' }, scene.description) : null)
                : h('p', { className: 'gp-muted' }, '（未返回场景信息）'),
              h('h3', null, `物件（${objects.length}）`),
              objects.length
                ? h('ul', { className: 'gp-list' }, objects.map((object) => h('li', { key: object.id || object.name, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('strong', null, object.name || object.id || '?'),
                    h('span', { className: 'gp-faint gp-mono' }, object.id || ''),
                    h(Badge, null, object.type || 'object'),
                    h('span', { className: 'gp-grow gp-muted' }, `位置：${object.location || '?'}`),
                    object.visibility && object.visibility !== 'visible' ? h(Badge, { tone: 'warn' }, object.visibility) : null),
                  object.state && isObj(object.state) && Object.keys(object.state).length
                    ? h('p', { className: 'gp-faint gp-mono' }, Object.keys(object.state).map((key) => `${key}=${valueText(object.state[key], 32)}`).join('；'))
                    : null)))
                : h('p', { className: 'gp-muted' }, '暂无物件。')),
            h('section', { className: 'gp-card' },
              h('h2', null, '容器'),
              containers.length
                ? h('ul', { className: 'gp-list' }, containers.map((container) => h('li', { key: container.id || container.name, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('strong', null, containerName(container)),
                    h('span', { className: 'gp-faint gp-mono' }, container.id || ''),
                    h(Badge, null, `容量 ${asArray(container.inventory).length}/${container.capacity === undefined ? '?' : container.capacity}`),
                    h('span', { className: 'gp-grow gp-muted' }, `位置：${container.location || '?'}`)),
                  h('p', { className: 'gp-muted' }, asArray(container.inventory).length
                    ? `内容物：${container.inventory.map((id) => `${objectNames[id] || id}${objectNames[id] ? `[${id}]` : ''}`).join('、')}`
                    : '空'))))
                : h('p', { className: 'gp-muted' }, '暂无容器。'),
              h('h3', null, '最近观察'),
              observations.length
                ? h('ul', { className: 'gp-list gp-scroll' }, observations.slice(-8).reverse().map((item, index) => h('li', { key: item.id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-grow gp-muted' }, shortText(item.text || item, 180)),
                    h('span', { className: 'gp-faint' }, fmtTime(item.created_at))) )))
                : h('p', { className: 'gp-muted' }, '暂无观察记录。'),
              selfState ? h('div', { className: 'gp-col' },
                h('h3', null, '自我状态'),
                h('p', { className: 'gp-muted gp-preline' }, selfState.summary || '暂无动作')) : null)),

          environment ? h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('div', { className: 'gp-col', style: { gap: '2px' } },
                h('h2', null, '周围环境（维护层）'),
                h('span', { className: 'gp-faint' }, '固定位置 + 动态变化：位置/身体/手机屏幕/道具由维护层随行动更新；意识层无工具')),
              h('div', { className: 'gp-row' },
                h(Badge, { tone: 'ok' }, `${envPos.scene_name || envPos.scene || '?'}·${envPos.place || envPos.location || '?'}`),
                h(Badge, { tone: envPhone.held ? 'ok' : 'warn' }, `手机 ${envPhone.held ? '在手上' : '不在手上'}`),
                h(Badge, null, `屏幕 ${envPhone.screen_text || '?'}`))),
            h('div', { className: 'gp-row' },
              h(Badge, { tone: 'info' }, `当前时间 ${envTime.brief || envTime.now || '—'}`),
              h(Badge, { tone: envWeather.synced ? 'ok' : 'warn' }, `今日天气 ${shortText(envWeather.description || '尚未同步', 60)}`),
              h(Badge, { tone: envSleep.asleep ? 'warn' : '' }, `睡眠 ${shortText(envSleep.brief || '还没睡过', 46)}`),
              envToday.summary ? h(Badge, null, `今天 ${shortText(envToday.summary, 46)}`) : null),
            h('p', { className: 'gp-muted gp-preline' }, `固定环境：${envFixed.layout || '—'}`),
            h('div', { className: 'gp-row' },
              h(Badge, null, `鞋 ${envBody.shoes_on ? '穿着' : '没穿'}`),
              h(Badge, null, `脸 ${envBody.face_washed ? '洗过' : '没洗'}`),
              h(Badge, null, `牙 ${envBody.teeth_brushed ? '刷过' : '没刷'}`),
              h(Badge, null, `门 ${envBody.door_open ? '开着' : '关着'}`),
              h(Badge, null, `床 ${envBody.in_bed ? '在床上' : '不在床上'}`),
              h(Badge, null, `饭 ${envBody.ate ? '吃过了' : '还没吃'}`),
              h(Badge, null, `手里 ${envBody.holding || '空'}`)),
            envPhone.screen_text ? h('p', { className: 'gp-muted' }, `手机屏幕：${envPhone.screen_text}${asArray(envPhone.screen_lines).length ? `（${asArray(envPhone.screen_lines).slice(0, 3).join(' / ')}）` : ''}`) : null,
            asArray(envDyn.nearby).length ? h('p', { className: 'gp-faint gp-preline' }, `附近道具：${asArray(envDyn.nearby).slice(0, 14).map((p) => `${p.name || p.id}@${p.location || '?'}`).join('、')}`) : null,
            asArray(envDyn.recent_changes).length ? h('p', { className: 'gp-faint gp-preline' }, `最近变化：${asArray(envDyn.recent_changes).slice(0, 3).map((r) => shortText(r.summary || r.text || '', 90)).join('；')}`) : null
          ) : null,

          phone ? h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('div', { className: 'gp-col', style: { gap: '2px' } },
                h('h2', null, '手机与外部消息'),
                h('span', { className: 'gp-faint' }, '外部平台（QQ / Bilibili / 微信 / Telegram / Discord / Slack / 电话 / 群聊…）消息先落在手机上；手机门控未通过时只排队，不触发 AI')),
              h('div', { className: 'gp-row' },
                h(Badge, { tone: phoneHeld ? 'ok' : 'warn' }, phoneHeld ? '手机在手上' : '未拿在手上'),
                h(Badge, null, `位置 ${phone.location || '?'}`),
                h(Badge, null, `屏幕 ${phoneState.screen || '?'}`),
                h(Badge, { tone: Number(phone.pending) > 0 ? 'warn' : '' }, `排队/未读 ${phone.pending === undefined || phone.pending === null ? '—' : phone.pending}`),
                h(Badge, { tone: Number(phone.unanswered) > 0 ? 'info' : '' }, `待回复 ${phone.unanswered === undefined || phone.unanswered === null ? '—' : phone.unanswered}`),
                h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新'))),
            phoneHeld
              ? null
              : h('div', { className: 'gp-banner warn' },
                h('span', { className: 'gp-grow' }, '手机未拿在手上：外部消息只在手机上排队，AI 还看不到、也不会触发回复。点下方「拿手机（take phone）」后才会送达并触发 AI；phone_look / phone_reply 需要手机在手。')),
            phoneMessages.length
              ? h('ul', { className: 'gp-list gp-scroll' }, phoneMessages.slice(0, 20).map((message, index) => {
                const status = message.status || 'pending'
                return h('li', { key: message.id || `pmsg-${index}`, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: phoneStatusTone(status) }, `${status} · ${phoneStatusLabel(status)}`),
                    h('span', { className: 'gp-mono gp-faint' }, message.id || 'pmsg'),
                    h('strong', null, `${message.platform || '?'} · ${message.sender || message.user_id || '?'}`),
                    h(Badge, null, message.kind === 'notification' ? '通知' : '消息'),
                    h('span', { className: 'gp-grow' }),
                    h('span', { className: 'gp-faint' }, fmtTime(message.received_at))),
                  h('p', { className: 'gp-preline' }, message.content || '（无内容）'),
                  h('div', { className: 'gp-row', style: { gap: '6px' } },
                    message.thread_id ? h('span', { className: 'gp-faint gp-mono' }, `thread ${message.thread_id}`) : null,
                    message.delivered_at ? h('span', { className: 'gp-faint' }, `送达 ${fmtTime(message.delivered_at)}`) : null,
                    message.replied_at ? h('span', { className: 'gp-faint' }, `已回复 ${fmtTime(message.replied_at)}`) : null,
                    message.reply_outbox_id ? h('span', { className: 'gp-faint gp-mono' }, `reply_outbox=${message.reply_outbox_id}`) : null))
              }))
              : h('div', { className: 'gp-empty' }, '手机收件箱为空：外部平台消息会先落在这里；拿到手机后才会送达并触发 AI 回复。'),
            h('p', { className: 'gp-faint gp-preline' }, `${phone.note || '外部平台消息先落在手机上；只有 AI 拿到手机（take phone / phone_look）后才会看到内容并触发回复；phone_look / phone_reply 需要手机在手。'} 回复用 phone_reply（content + 可选 message_id）进入 Outbox；手机放回书桌（put phone {container:"desk"}）后外部消息重新排队。`)) : null,

          h('section', { className: 'gp-card' },
            h('h2', null, '执行世界动作'),
            h('p', { className: 'gp-muted' }, '动作只改变 Galaxy 的模拟世界并记入动作账本，不是现实世界操作；只有成功且非角色扮演的动作才改库存/状态；失败会记录并不改世界。手机门控：take phone 拿到手机并送达排队消息；phone_look / phone_reply 需要手机在手；phone_reply 用 params.content（可选 message_id）回复并进入 Outbox；put phone {container:"desk"} 放回书桌；之后新到的外部消息重新排队（未拿手机时 AI 看不到任何消息）。'),
            h('div', { className: 'gp-row' },
              h('span', { className: 'gp-faint' }, '手机预设（点击填入表单，不直接执行）：'),
              PHONE_PRESETS.map((preset) => h('button', { key: preset.intent, type: 'button', className: 'sm', onClick: () => applyPreset(preset) }, preset.label))),
            h('form', { className: 'gp-form', onSubmit: submit },
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'intent（动作）', grow: true },
                  h(React.Fragment, null,
                    h('input', { value: intent, list: 'gp-world-intents', placeholder: 'look / take / put / move / use / cook / clean / read / rest / phone_look / phone_reply', onChange: (event) => setIntent(event.target.value) }),
                    h('datalist', { id: 'gp-world-intents' }, WORLD_INTENTS.map((item) => h('option', { key: item, value: item }))))),
                h(Field, { label: 'target（目标物件/容器 id，可选）', grow: true },
                  h(React.Fragment, null,
                    h('input', { value: target, list: 'gp-world-targets', placeholder: 'fridge_fish_01 / pot / fridge / book / phone / bed', onChange: (event) => setTarget(event.target.value) }),
                    h('datalist', { id: 'gp-world-targets' }, objects.map((object) => h('option', { key: object.id, value: object.id }, object.name || object.id)),
                      containers.map((container) => h('option', { key: container.id, value: container.id }, containerName(container))))))),
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'params（JSON 对象，可选）', grow: true, hint: '例如 {"container":"fridge"}、{"to":"desk"}、{"content":"好的","message_id":"pmsg_..."}（phone_reply）、{"container":"desk"}（put phone）' },
                  h('input', { value: paramsText, className: 'gp-mono', placeholder: '{}', onChange: (event) => setParamsText(event.target.value) })),
                h(Check, { checked: roleplay, onChange: setRoleplay }, '角色扮演动作（仅模拟，不改世界）'),
                h('button', { type: 'submit', className: 'primary', disabled: busy }, busy ? '执行中…' : '执行动作')),
              actError ? h('div', { className: 'gp-banner err', role: 'alert' }, h('span', { className: 'gp-grow' }, actError)) : null,
              actResult ? h('div', { className: 'gp-col' },
                h('div', { className: 'gp-row' },
                  h(Badge, { tone: actResult.ok === false || actResult.status === 'failed' ? 'err' : 'ok' }, actResult.status || (actResult.ok === false ? 'failed' : 'executed')),
                  actResult.simulated || actResult.roleplay ? h(Badge, { tone: 'info' }, '模拟/角色扮演（未改世界）') : null,
                  h('span', { className: 'gp-grow' }, `${actResult.intent || intent}${actResult.target || target ? ` → ${actResult.target || target}` : ''}`),
                  actResult.action_id ? h('span', { className: 'gp-faint gp-mono' }, actResult.action_id) : null),
                actResult.ok === false || actResult.status === 'failed'
                  ? h('p', { className: 'gp-err gp-preline' }, `失败：${actResult.error || '动作未执行'}`)
                  : (actResult.observation ? h('p', { className: 'gp-muted gp-preline' }, `观察：${actResult.observation}`) : null),
                asArray(actResult.effects).length || (isObj(actResult.effects) && Object.keys(actResult.effects).length)
                  ? h('div', { className: 'gp-col' }, h('span', { className: 'gp-faint' }, 'effects'), h(JsonPre, { value: actResult.effects }))
                  : null,
                h('details', { className: 'gp-details' },
                  h('summary', null, '完整响应 JSON'),
                  h('div', { className: 'gp-detailsbody' }, h(JsonPre, { value: actResult })))) : null))
        ) : (!poll.loading ? h(Empty, null, '暂时无法读取世界状态。请确认后端在线后重试。', h('div', { className: 'gp-row', style: { justifyContent: 'center', marginTop: '8px' } }, h('button', { type: 'button', className: 'primary', onClick: poll.reload }, '重试'))) : h(Empty, null, '正在读取世界…')))
    }

    // -----------------------------------------------------------------------
    // Actions
    // -----------------------------------------------------------------------

    function ActionsTab(props) {
      const { api, refreshTick, threadId } = props
      const [scope, setScope] = useState('all')
      const [selectedId, setSelectedId] = useState(null)
      const poll = usePolling(async () => {
        const query = { limit: 50 }
        if (scope === 'current' && threadId) query.thread_id = threadId
        return api('actions', { query })
      }, [refreshTick, scope, threadId])
      const data = isObj(poll.data) ? poll.data : null
      const actions = asArray(data && data.actions)
      const selfState = data && isObj(data.self_state) ? data.self_state : null
      const selected = selectedId ? actions.find((action) => action && action.id === selectedId) || null : null
      const canCurrent = Boolean(threadId)

      return h('div', { className: 'gp-tab' },
        h('section', { className: 'gp-card tight' },
          h('div', { className: 'gp-row between' },
            h('div', { className: 'gp-col', style: { gap: '1px' } },
              h('h2', null, '动作账本'),
              h('span', { className: 'gp-faint' }, '所有 speech / world / outbox / memory / persona / tool / autonomous 动作都记在这里；只有 executed 的世界动作改变世界。')),
            h('div', { className: 'gp-row' },
              h('select', { value: scope, onChange: (event) => { setScope(event.target.value); setSelectedId(null) } },
                h('option', { value: 'all' }, '全部线程'),
                h('option', { value: 'current', disabled: !canCurrent }, canCurrent ? `当前线程 ${shortText(threadId, 18)}` : '当前线程（未选择）')),
              h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新')))),
        h(PollBanner, { poll, label: '读取动作账本' }),
        selfState ? h('section', { className: 'gp-card' },
          h('h2', null, '自我状态'),
          h('p', { className: 'gp-muted gp-preline' }, selfState.summary || '暂无动作'),
          h('div', { className: 'gp-grid' },
            h('div', { className: 'gp-col' },
              h('h3', null, `做了（${asArray(selfState.did).length}）`),
              asArray(selfState.did).length ? h('ul', { className: 'gp-list' }, selfState.did.map((item, index) => h('li', { key: item.action_id || index, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h(Badge, { tone: statusTone(item.status) }, item.status || 'executed'),
                  item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                  h('span', { className: 'gp-grow' }, shortText(item.label || item.intent || item.kind || '动作', 100)),
                  h('span', { className: 'gp-faint gp-mono' }, item.action_id || ''))))) : h('p', { className: 'gp-muted' }, '暂无')),
            h('div', { className: 'gp-col' },
              h('h3', null, `失败 / 待执行（${asArray(selfState.failed).length + asArray(selfState.pending).length}）`),
              asArray(selfState.failed).length || asArray(selfState.pending).length
                ? h('ul', { className: 'gp-list' }, [...asArray(selfState.failed), ...asArray(selfState.pending)].map((item, index) => h('li', { key: item.id || item.action_id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: statusTone(item.status) }, item.status || 'failed'),
                    h('span', { className: 'gp-grow' }, `${item.kind || '?'} · ${[item.intent, item.target].filter(Boolean).join(' ') || '?'}`),
                    h('span', { className: 'gp-faint gp-mono' }, item.id || item.action_id || '')),
                  item.error ? h('p', { className: 'gp-err' }, shortText(item.error, 160)) : null))) : h('p', { className: 'gp-muted' }, '暂无')),
            h('div', { className: 'gp-col' },
              h('h3', null, `待发 Outbox（${asArray(selfState.pending_outbox).length}）`),
              asArray(selfState.pending_outbox).length
                ? h('ul', { className: 'gp-list' }, selfState.pending_outbox.map((item, index) => h('li', { key: item.id || index, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: 'warn' }, 'pending'),
                    h('span', { className: 'gp-faint' }, item.target && typeof item.target === 'object' ? `${item.target.channel || '?'}→${item.target.to || '?'}` : '')),
                  h('p', { className: 'gp-muted' }, shortText(item.content || '', 120))))) : h('p', { className: 'gp-muted' }, '暂无')))) : null,
        h(PollBanner, { poll, label: '读取动作账本' }),
        actions.length
          ? h('div', { className: 'gp-split' },
            h('section', { className: 'gp-card tight' },
              h('div', { className: 'gp-events' }, actions.map((action) => {
                const id = action.id || `${action.created_at}-${action.intent}`
                return h('div', {
                  key: id, className: `gp-item clickable${selectedId === id ? ' selected' : ''}`, role: 'button', tabIndex: 0,
                  onClick: () => setSelectedId(selectedId === id ? null : id),
                  onKeyDown: (event) => { if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); setSelectedId(selectedId === id ? null : id) } },
                },
                  h('div', { className: 'gp-itemhead' },
                    h(Badge, { tone: statusTone(action.status) }, action.status || '?'),
                    h(Badge, null, action.kind || '?'),
                    action.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                    h('span', { className: 'gp-grow' }, `${action.intent || '?'}${action.target ? ` → ${action.target}` : ''}`)),
                  h('div', { className: 'gp-row', style: { gap: '6px' } },
                    h('span', { className: 'gp-faint gp-mono' }, action.id || ''),
                    h('span', { className: 'gp-faint gp-grow', style: { textAlign: 'right' } }, fmtTime(action.created_at || action.executed_at))),
                  action.error ? h('p', { className: 'gp-err' }, shortText(action.error, 140)) : null,
                  action.result && isObj(action.result) && action.result.text ? h('p', { className: 'gp-muted' }, `说：${shortText(action.result.text, 110)}`) : null)
              }))),
            h('section', { className: 'gp-card' },
              selected
                ? h(React.Fragment, null,
                  h('div', { className: 'gp-row between' },
                    h('h2', null, '动作详情'),
                    h('button', { type: 'button', className: 'sm ghost', onClick: () => setSelectedId(null) }, '关闭')),
                  h(KeyValue, { rows: [
                    ['id', selected.id || '—'],
                    ['kind / status', `${selected.kind || '?'} / ${selected.status || '?'}`],
                    ['intent / target', `${selected.intent || '—'} / ${selected.target || '—'}`],
                    ['actor', selected.actor || '—'],
                    ['thread', selected.thread_id || '—'],
                    ['roleplay', selected.roleplay ? 'true' : 'false'],
                    ['created_at', fmtTime(selected.created_at)],
                    ['executed_at', fmtTime(selected.executed_at)],
                    ['error', selected.error || '—'],
                  ] }),
                  h(JsonPre, { value: selected, tall: true }))
                : h(React.Fragment, null,
                  h('h2', null, '动作详情'),
                  h('p', { className: 'gp-muted' }, '点击左侧动作查看 result / effect / params / evidence 等完整字段。')))
          )
          : (!poll.loading ? h(Empty, null, '暂无动作记录。') : h(Empty, null, '正在读取动作账本…')))
    }

    // -----------------------------------------------------------------------
    // Memory
    // -----------------------------------------------------------------------

    function MemoryTab(props) {
      const { api, refreshTick, threadId } = props
      const [scope, setScope] = useState('all')
      const [query, setQuery] = useState('')
      const [searchAllowRoleplay, setSearchAllowRoleplay] = useState(false)
      const [searchAllowCross, setSearchAllowCross] = useState(false)
      const [searching, setSearching] = useState(false)
      const [searchResult, setSearchResult] = useState(null)
      const [searchError, setSearchError] = useState('')
      const [gist, setGist] = useState('')
      const [detail, setDetail] = useState('')
      const [kind, setKind] = useState('episode')
      const [cues, setCues] = useState('')
      const [roleplay, setRoleplay] = useState(false)
      const [addBusy, setAddBusy] = useState(false)
      const [selectedId, setSelectedId] = useState(null)
      const [editingId, setEditingId] = useState(null)
      const [editGist, setEditGist] = useState('')
      const [editDetail, setEditDetail] = useState('')
      const [editCues, setEditCues] = useState('')
      const [busy, setBusy] = useState('')
      const [notice, setNotice] = useState(null)

      const poll = usePolling(async () => {
        const queryParams = { limit: 100 }
        if (scope === 'current' && threadId) queryParams.thread_id = threadId
        return api('memory', { query: queryParams })
      }, [refreshTick, scope, threadId])

      const items = asArray(poll.data && poll.data.items)
      const selected = selectedId ? items.find((item) => item && item.id === selectedId) || null : null

      const runSearch = async (event) => {
        if (event) event.preventDefault()
        const q = query.trim()
        if (!q || searching) return
        setSearching(true)
        setSearchError('')
        try {
          const body = { query: q, limit: 10, allow_roleplay: searchAllowRoleplay, allow_cross_thread: searchAllowCross }
          if (scope === 'current' && threadId) body.thread_id = threadId
          const response = await api('memory/search', { method: 'POST', body })
          setSearchResult(response)
        } catch (error) {
          setSearchError(error && error.message ? error.message : String(error))
          setSearchResult(null)
        } finally {
          setSearching(false)
        }
      }

      const clearSearch = () => {
        setSearchResult(null)
        setSearchError('')
        setQuery('')
      }

      const addMemory = async (event) => {
        if (event) event.preventDefault()
        const g = gist.trim()
        if (!g || addBusy) return
        setAddBusy(true)
        setNotice(null)
        try {
          const body = { gist: g, kind, roleplay }
          if (detail.trim()) body.detail = detail.trim()
          const cueList = cues.split(/[\n,，;；]+/).map((item) => item.trim()).filter(Boolean)
          if (cueList.length) body.cues = cueList
          if (scope === 'current' && threadId) body.thread_id = threadId
          const response = await api('memory', { method: 'POST', body })
          const item = response && isObj(response.item) ? response.item : {}
          setNotice({ tone: 'ok', text: `已记住 [${item.id || '?'}]：${shortText(item.gist || g, 80)}` })
          setGist('')
          setDetail('')
          setCues('')
          poll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: `写入失败：${error.message || error}` })
        } finally {
          setAddBusy(false)
        }
      }

      const forget = async (item) => {
        if (!item || !item.id || busy) return
        const confirmed = typeof window !== 'undefined' && typeof window.confirm === 'function'
          ? window.confirm(`确认遗忘记忆 [${item.id}]？\n${shortText(item.gist || '', 100)}\n（保留墓碑与审计事件，但不再参与普通检索。）`)
          : true
        if (!confirmed) return
        setBusy(`forget:${item.id}`)
        setNotice(null)
        try {
          await api('memory/forget', { method: 'POST', body: { id: item.id, reason: 'panel forget' } })
          setNotice({ tone: 'ok', text: `已遗忘 [${item.id}]（tombstone）` })
          if (selectedId === item.id) setSelectedId(null)
          poll.reload()
          if (searchResult) void runSearch()
        } catch (error) {
          setNotice({ tone: 'err', text: `遗忘失败：${error.message || error}` })
        } finally {
          setBusy('')
        }
      }

      const startEdit = (item) => {
        setEditingId(item.id)
        setEditGist(item.gist || '')
        setEditDetail(item.detail || '')
        setEditCues(asArray(item.cues).join(', '))
      }

      const saveEdit = async (item) => {
        if (!item || !item.id || busy) return
        const g = editGist.trim()
        if (!g) {
          setNotice({ tone: 'err', text: '纠正后的 gist 不能为空' })
          return
        }
        setBusy(`correct:${item.id}`)
        setNotice(null)
        try {
          const body = { id: item.id, gist: g }
          body.detail = editDetail.trim()
          body.cues = editCues.split(/[\n,，;；]+/).map((x) => x.trim()).filter(Boolean)
          await api('memory/correct', { method: 'POST', body })
          setNotice({ tone: 'ok', text: `已纠正 [${item.id}]` })
          setEditingId(null)
          poll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: `纠正失败：${error.message || error}` })
        } finally {
          setBusy('')
        }
      }

      const memoryItem = (item) => {
        const id = item.id || '?'
        const isSelected = selectedId === id
        const editing = editingId === id
        return h('li', { key: id, className: `gp-item${isSelected ? ' selected' : ''}` },
          h('div', { className: 'gp-itemhead' },
            h('span', { className: 'gp-mono gp-faint' }, id),
            h(Badge, { tone: item.roleplay ? 'info' : '' }, item.kind || 'episode'),
            item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
            item.tombstone || item.status === 'deleted' ? h(Badge, { tone: 'err' }, '已遗忘') : null,
            h('span', { className: 'gp-grow' }),
            h('button', { type: 'button', className: 'sm ghost', onClick: () => setSelectedId(isSelected ? null : id) }, isSelected ? '收起' : '详情')),
          h('p', { className: 'gp-preline' }, item.gist || '（无 gist）'),
          h('div', { className: 'gp-row', style: { gap: '6px' } },
            h('span', { className: 'gp-faint' }, fmtTime(item.created_at)),
            item.thread_id ? h('span', { className: 'gp-faint gp-mono' }, shortText(item.thread_id, 22)) : h('span', { className: 'gp-faint' }, '全局'),
            item.source ? h('span', { className: 'gp-faint' }, item.source) : null,
            asArray(item.cues).slice(0, 5).map((cue) => h('span', { key: cue, className: 'gp-chip static' }, cue)),
            h('span', { className: 'gp-grow' }),
            h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => (editing ? setEditingId(null) : startEdit(item)) }, editing ? '取消纠正' : '纠正'),
            h('button', { type: 'button', className: 'sm danger', disabled: Boolean(busy), onClick: () => void forget(item) }, busy === `forget:${id}` ? '遗忘中…' : '遗忘')),
          editing ? h('div', { className: 'gp-form', style: { marginTop: '4px' } },
            h(Field, { label: 'gist' }, h('input', { value: editGist, onChange: (event) => setEditGist(event.target.value) })),
            h(Field, { label: 'detail（可选）' }, h('textarea', { value: editDetail, rows: 2, onChange: (event) => setEditDetail(event.target.value) })),
            h(Field, { label: 'cues（逗号/换行分隔）' }, h('input', { value: editCues, onChange: (event) => setEditCues(event.target.value) })),
            h('div', { className: 'gp-row' },
              h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy), onClick: () => void saveEdit(item) }, busy === `correct:${id}` ? '保存中…' : '保存纠正'),
              h('span', { className: 'gp-faint' }, '纠正会保留审计事件并更新 gist/detail/cues'))) : null,
          isSelected ? h('div', { className: 'gp-col', style: { marginTop: '4px' } },
            item.detail ? h('p', { className: 'gp-muted gp-preline' }, item.detail) : null,
            h('details', { className: 'gp-details' },
              h('summary', null, '完整记忆 JSON'),
              h('div', { className: 'gp-detailsbody' }, h(JsonPre, { value: item })))) : null)
      }

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h('div', { className: 'gp-grid wide' },
          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('div', { className: 'gp-col', style: { gap: '1px' } },
                h('h2', null, '记忆检索'),
                h('span', { className: 'gp-faint' }, '按语义 + 线索检索；默认只含当前范围（线程 + 全局）；角色扮演/跨线程需显式勾选。引用时保留 [mem_id]。')),
              h('select', { value: scope, onChange: (event) => { setScope(event.target.value); setSelectedId(null); setSearchResult(null) } },
                h('option', { value: 'all' }, '全部（线程 + 全局）'),
                h('option', { value: 'current', disabled: !threadId }, threadId ? `当前线程 ${shortText(threadId, 18)}` : '当前线程（未选择）'))),
            h('form', { className: 'gp-form', onSubmit: runSearch },
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'query', grow: true }, h('input', { value: query, placeholder: '例如：用户喜欢什么 / 星桥项目', onChange: (event) => setQuery(event.target.value) })),
                h('button', { type: 'submit', className: 'primary', disabled: searching || !query.trim() }, searching ? '检索中…' : '检索'),
                searchResult ? h('button', { type: 'button', onClick: clearSearch }, '清除结果') : null),
              h('div', { className: 'gp-row' },
                h(Check, { checked: searchAllowRoleplay, onChange: setSearchAllowRoleplay }, '包含角色扮演记忆'),
                h(Check, { checked: searchAllowCross, onChange: setSearchAllowCross }, '允许跨线程'))),
            searchError ? h('div', { className: 'gp-banner err' }, h('span', { className: 'gp-grow' }, `检索失败：${searchError}`)) : null,
            searchResult ? h('div', { className: 'gp-col' },
              h('div', { className: 'gp-row' },
                h('h3', null, `检索结果（${asArray(searchResult.items).length}${searchResult.total !== undefined ? ` / 共 ${searchResult.total}` : ''}）`),
                asArray(searchResult.ignored_cues).length ? h('span', { className: 'gp-faint' }, `忽略线索：${searchResult.ignored_cues.join('、')}`) : null),
              asArray(searchResult.items).length
                ? h('ul', { className: 'gp-list' }, searchResult.items.map((item) => h('li', { key: item.id || item.gist, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('span', { className: 'gp-mono' }, item.id || '?'),
                    Number.isFinite(Number(item.score)) ? h(Badge, { tone: 'info' }, `score ${Number(item.score).toFixed(2)}`) : null,
                    item.kind ? h(Badge, null, item.kind) : null,
                    item.roleplay ? h(Badge, { tone: 'info' }, '角色扮演') : null,
                    item.thread_id ? h('span', { className: 'gp-faint gp-mono' }, shortText(item.thread_id, 22)) : h('span', { className: 'gp-faint' }, '全局')),
                  h('p', { className: 'gp-preline' }, item.gist || ''),
                  asArray(item.matched_cues).length ? h('span', { className: 'gp-faint' }, `命中线索：${item.matched_cues.join('、')}`) : null)))
                : h('p', { className: 'gp-muted' }, '没有找到相关记忆。')) : null),
          h('section', { className: 'gp-card' },
            h('h2', null, '写入记忆'),
            h('form', { className: 'gp-form', onSubmit: addMemory },
              h(Field, { label: 'gist（一句话要点）' }, h('input', { value: gist, placeholder: '例如：用户喜欢清蒸鱼', onChange: (event) => setGist(event.target.value) })),
              h(Field, { label: 'detail（可选）' }, h('textarea', { value: detail, rows: 2, placeholder: '补充细节、上下文', onChange: (event) => setDetail(event.target.value) })),
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'kind' },
                  h('select', { value: kind, onChange: (event) => setKind(event.target.value) },
                    h('option', { value: 'episode' }, 'episode'),
                    h('option', { value: 'claim' }, 'claim'),
                    h('option', { value: 'preference' }, 'preference'),
                    h('option', { value: 'consolidation' }, 'consolidation'))),
                h(Field, { label: 'cues（逗号/换行分隔）', grow: true }, h('input', { value: cues, placeholder: '鱼, 晚饭', onChange: (event) => setCues(event.target.value) })),
                h(Check, { checked: roleplay, onChange: setRoleplay }, '角色扮演记忆')),
              h('div', { className: 'gp-row' },
                h('button', { type: 'submit', className: 'primary', disabled: addBusy || !gist.trim() }, addBusy ? '写入中…' : '记住'),
                h('span', { className: 'gp-faint' }, '敏感内容会被后端拒绝；写入后返回 mem_id 并记录事件。'),
                h('span', { className: 'gp-grow' }),
                h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新列表'))))),
        h(PollBanner, { poll, label: '读取记忆' }),
        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-row between' },
            h('h2', null, `记忆列表（${items.length}）`),
            h('span', { className: 'gp-faint' }, `范围：${scope === 'current' && threadId ? `当前线程 ${shortText(threadId, 20)} + 全局` : '全部'} · 更新于 ${fmtClock(poll.syncedAt)}`)),
          items.length
            ? h('ul', { className: 'gp-list' }, items.map(memoryItem))
            : h(Empty, null, poll.loading ? '正在读取记忆…' : '还没有记忆。可以在对话中自然提起，或在上方手动写入一条。')))
    }

    // -----------------------------------------------------------------------
    // Outbox
    // -----------------------------------------------------------------------

    function OutboxTab(props) {
      const { api, refreshTick, threadId } = props
      const [status, setStatus] = useState('')
      const [channel, setChannel] = useState('web')
      const [to, setTo] = useState('user')
      const [kind, setKind] = useState('reply')
      const [content, setContent] = useState('')
      const [idempotencyKey, setIdempotencyKey] = useState('')
      const [busy, setBusy] = useState('')
      const [notice, setNotice] = useState(null)
      const [viewItem, setViewItem] = useState(null)
      const poll = usePolling(() => api('outbox', { query: { limit: 60, status: status || undefined } }), [refreshTick, status])
      const data = isObj(poll.data) ? poll.data : null
      const items = asArray(data && data.items)
      const byStatus = data && isObj(data.by_status) ? data.by_status : {}

      const enqueue = async (event) => {
        if (event) event.preventDefault()
        const text = content.trim()
        if (!text || busy) return
        setBusy('enqueue')
        setNotice(null)
        try {
          const body = { channel: channel.trim() || 'web', to: to.trim() || 'user', kind, content: text }
          if (threadId) body.thread_id = threadId
          if (idempotencyKey.trim()) body.idempotency_key = idempotencyKey.trim()
          const response = await api('outbox', { method: 'POST', body })
          const item = response && isObj(response.item) ? response.item : {}
          setNotice({ tone: 'ok', text: `已加入 Outbox [${item.id || '?'}]，状态 ${item.status || 'pending'}（尚未投递）` })
          setContent('')
          setIdempotencyKey('')
          poll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: `入队失败：${error.message || error}` })
        } finally {
          setBusy('')
        }
      }

      const deliver = async (item, success) => {
        if (!item || !item.id || busy) return
        setBusy(`deliver:${item.id}:${success ? 'ok' : 'fail'}`)
        setNotice(null)
        try {
          const body = success
            ? { success: true, receipt: { channel: (item.target && item.target.channel) || channel || 'web', delivered_by: 'dsh-galaxy-person-panel', at: new Date().toISOString() } }
            : { success: false, error: 'panel marked delivery failed' }
          const response = await api(`outbox/${encodeURIComponent(item.id)}/deliver`, { method: 'POST', body })
          if (response && response.already_final) {
            setNotice({ tone: 'warn', text: `[${item.id}] 已是终态（${response.item && response.item.status ? response.item.status : 'final'}），未重复投递` })
          } else {
            setNotice({ tone: success ? 'ok' : 'warn', text: `[${item.id}] 已标记为${success ? '已投递（sent）' : '投递失败（failed）'}` })
          }
          poll.reload()
        } catch (error) {
          setNotice({ tone: 'err', text: `投递处理失败：${error.message || error}` })
        } finally {
          setBusy('')
        }
      }

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h('div', { className: 'gp-grid wide' },
          h('section', { className: 'gp-card' },
            h('h2', null, 'Outbox 入队'),
            h('p', { className: 'gp-muted' }, '只是把待发内容写进 Outbox；不会真正发给外部联系人。真正发送由通道适配器消费，或由下方「投递」按钮记录回执。'),
            h('form', { className: 'gp-form', onSubmit: enqueue },
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'channel', grow: true }, h('input', { value: channel, placeholder: 'web / wechat / qq / phone / group / dsh', onChange: (event) => setChannel(event.target.value) })),
                h(Field, { label: 'to', grow: true }, h('input', { value: to, placeholder: 'user', onChange: (event) => setTo(event.target.value) })),
                h(Field, { label: 'kind' },
                  h('select', { value: kind, onChange: (event) => setKind(event.target.value) },
                    h('option', { value: 'reply' }, 'reply'),
                    h('option', { value: 'proactive' }, 'proactive')))),
              h(Field, { label: 'content' }, h('textarea', { value: content, rows: 3, placeholder: '要入队的消息内容', onChange: (event) => setContent(event.target.value) })),
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'idempotency_key（可选，防重复入队）', grow: true }, h('input', { value: idempotencyKey, placeholder: '可留空', onChange: (event) => setIdempotencyKey(event.target.value) })),
                h('button', { type: 'submit', className: 'primary', disabled: busy === 'enqueue' || !content.trim() }, busy === 'enqueue' ? '入队中…' : '加入 Outbox')),
              h('p', { className: 'gp-faint' }, threadId ? `归属线程：${threadId}（当前对话线程）` : '未选择线程：Outbox 项不归属具体线程'))),
          h('section', { className: 'gp-card' },
            h('h2', null, '投递状态'),
            h('p', { className: 'gp-muted' }, 'pending=待投递；sent=已投递；failed=失败可重试；dead=死信终态。投递只记录回执与动作账本，本面板不连接外部通道。'),
            h('div', { className: 'gp-row' },
              h(Badge, { tone: 'warn' }, `pending ${byStatus.pending === undefined ? '—' : byStatus.pending}`),
              h(Badge, { tone: 'ok' }, `sent ${byStatus.sent === undefined ? '—' : byStatus.sent}`),
              h(Badge, { tone: 'err' }, `failed ${byStatus.failed === undefined ? '—' : byStatus.failed}`),
              h(Badge, { tone: 'err' }, `dead ${byStatus.dead === undefined ? '—' : byStatus.dead}`)),
            h('div', { className: 'gp-row' },
              h('span', { className: 'gp-faint' }, '筛选状态：'),
              ['', 'pending', 'sent', 'failed', 'dead'].map((value) => h('button', {
                key: value || 'all', type: 'button', className: `sm${status === value ? ' primary' : ''}`, onClick: () => setStatus(value),
              }, value || '全部')),
              h('span', { className: 'gp-grow' }),
              h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新')))),
        h(PollBanner, { poll, label: '读取 Outbox' }),
        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-row between' },
            h('h2', null, `Outbox 列表（${items.length}）`),
            h('span', { className: 'gp-faint' }, `更新于 ${fmtClock(poll.syncedAt)}`)),
          items.length
            ? h('ul', { className: 'gp-list' }, items.map((item) => {
              const id = item.id || '?'
              const final = ['sent', 'dead'].includes(item.status)
              const tone = statusTone(item.status)
              const target = item.target && typeof item.target === 'object' ? `${item.target.channel || '?'}→${item.target.to || '?'}` : '?'
              return h('li', { key: id, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h('span', { className: 'gp-mono gp-faint' }, id),
                  h(Badge, { tone }, item.status || 'pending'),
                  h(Badge, null, item.kind || 'reply'),
                  h('span', { className: 'gp-muted' }, target),
                  item.thread_id ? h('span', { className: 'gp-faint gp-mono' }, shortText(item.thread_id, 22)) : null,
                  h('span', { className: 'gp-grow' }),
                  h('span', { className: 'gp-faint' }, fmtTime(item.created_at))),
                h('p', { className: 'gp-preline' }, item.content || ''),
                h('div', { className: 'gp-row', style: { gap: '6px' } },
                  item.sent_at ? h('span', { className: 'gp-faint' }, `已投递 ${fmtTime(item.sent_at)}`) : null,
                  item.retry_count ? h('span', { className: 'gp-faint' }, `重试 ${item.retry_count} 次`) : null,
                  item.error ? h('span', { className: 'gp-err' }, `错误：${shortText(item.error, 100)}`) : null,
                  item.receipt && isObj(item.receipt) && Object.keys(item.receipt).length ? h('span', { className: 'gp-faint' }, `回执：${shortText(JSON.stringify(item.receipt), 100)}`) : null,
                  h('span', { className: 'gp-grow' }),
                  !final ? h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy), onClick: () => void deliver(item, true) }, busy === `deliver:${id}:ok` ? '投递中…' : '投递成功') : null,
                  !final ? h('button', { type: 'button', className: 'danger sm', disabled: Boolean(busy), onClick: () => void deliver(item, false) }, busy === `deliver:${id}:fail` ? '处理中…' : '标记失败') : null,
                  h('button', { type: 'button', className: 'sm ghost', onClick: () => setViewItem(viewItem && viewItem.id === id ? null : item) }, viewItem && viewItem.id === id ? '收起 JSON' : '查看 JSON')))
              }))
            : h(Empty, null, poll.loading ? '正在读取 Outbox…' : 'Outbox 是空的。可以在上方入队一条，或在对话中让模型产生 outbox。')),
        viewItem ? h('section', { className: 'gp-card' },
          h('div', { className: 'gp-row between' },
            h('h2', null, `Outbox 项 ${viewItem.id || ''}`),
            h('button', { type: 'button', className: 'sm ghost', onClick: () => setViewItem(null) }, '关闭')),
          h(JsonPre, { value: viewItem, tall: true })) : null)
    }

    // -----------------------------------------------------------------------
    // Local worker
    // -----------------------------------------------------------------------

    function WorkerTab(props) {
      const { api, refreshTick, threadId } = props
      const poll = usePolling(async () => {
        const [worker, jobs] = await Promise.all([
          api('local/worker'),
          api('local/jobs', { query: { limit: 20 } }),
        ])
        return { worker, jobs }
      }, [refreshTick])
      const worker = poll.data && isObj(poll.data.worker) ? poll.data.worker : null
      const status = worker && isObj(worker.status) ? worker.status : {}
      const jobs = asArray(poll.data && poll.data.jobs && poll.data.jobs.jobs).length
        ? poll.data.jobs.jobs
        : asArray(worker && worker.jobs)
      const [kind, setKind] = useState('l4')
      const [threadInput, setThreadInput] = useState(threadId || '')
      const [query, setQuery] = useState('')
      const [cues, setCues] = useState('')
      const [text, setText] = useState('')
      const [parsed, setParsed] = useState('{}')
      const [limit, setLimit] = useState('20')
      const [store, setStore] = useState(false)
      const [roleplay, setRoleplay] = useState(false)
      const [busy, setBusy] = useState('')
      const [runResult, setRunResult] = useState(null)
      const [runError, setRunError] = useState('')
      const [notice, setNotice] = useState(null)

      useEffect(() => { setThreadInput(threadId || '') }, [threadId])

      const buildBody = (overrideKind, override) => {
        const chosen = overrideKind || kind
        const body = { kind: chosen }
        const tid = String((override && override.thread_id !== undefined ? override.thread_id : threadInput) || '').trim()
        if (tid) body.thread_id = tid
        if (chosen === 'l4') {
          if (query.trim()) body.query = query.trim()
          const cueList = cues.split(/[\n,，;；]+/).map((item) => item.trim()).filter(Boolean)
          if (cueList.length) body.cues = cueList
        } else if (chosen === 'extract_memory') {
          if (!text.trim()) throw new Error('extract_memory 需要 text')
          body.text = text.trim()
          body.roleplay = roleplay
        } else if (chosen === 'validate') {
          let parsedValue
          try { parsedValue = JSON.parse(parsed || '{}') } catch { throw new Error('parsed 需为合法 JSON') }
          body.parsed = parsedValue
        } else if (chosen === 'consolidate') {
          if (override && override.query !== undefined && override.query) body.query = override.query
          else if (query.trim()) body.query = query.trim()
          const lim = Number(limit)
          if (Number.isFinite(lim) && lim > 0) body.limit = Math.min(100, Math.trunc(lim))
          body.store = override && override.store !== undefined ? Boolean(override.store) : Boolean(store)
        } else if (chosen === 'sensitive') {
          if (!text.trim()) throw new Error('sensitive 需要 text')
          body.text = text.trim()
        }
        return body
      }

      const runWorker = async (overrideKind, override) => {
        if (busy) return
        let body
        try {
          body = buildBody(overrideKind, override)
        } catch (error) {
          setRunError(error.message || String(error))
          return
        }
        const chosen = overrideKind || kind
        setBusy(chosen)
        setRunError('')
        setRunResult(null)
        setNotice(null)
        try {
          const response = await api('local/worker', { method: 'POST', body, timeoutMs: 60000 })
          setRunResult(response)
          setNotice({ tone: 'ok', text: `${chosen} 完成${response && response.job && response.job.id ? `（job ${response.job.id}）` : ''}` })
          poll.reload()
        } catch (error) {
          setRunError(error && error.message ? error.message : String(error))
        } finally {
          setBusy('')
        }
      }

      const consolidateNow = () => {
        const body = { kind: 'consolidate', store: true, limit: 20 }
        const tid = String(threadInput || '').trim()
        if (tid) body.thread_id = tid
        void (async () => {
          if (busy) return
          setBusy('consolidate')
          setRunError('')
          setRunResult(null)
          setNotice(null)
          try {
            const response = await api('local/worker', { method: 'POST', body, timeoutMs: 60000 })
            setRunResult(response)
            const summary = response && response.result && response.result.summary ? shortText(response.result.summary, 100) : ''
            setNotice({ tone: 'ok', text: `已巩固${summary ? `：${summary}` : ''}${response && response.result && response.result.memory ? '（已存为 consolidation 记忆）' : ''}` })
            poll.reload()
          } catch (error) {
            setRunError(error && error.message ? error.message : String(error))
          } finally {
            setBusy('')
          }
        })()
      }

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h('div', { className: 'gp-grid wide' },
          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-row between' },
              h('h2', null, '本地 Worker 状态'),
              h('button', { type: 'button', className: 'sm', onClick: poll.reload }, '刷新')),
            worker
              ? h(React.Fragment, null,
                h('div', { className: 'gp-row' },
                  h(Badge, { tone: status.enabled ? 'ok' : 'warn' }, status.enabled ? '已启用' : '未启用'),
                  h(Badge, { tone: status.provider_configured ? 'ok' : '' }, status.provider_configured ? '本地端点已配置' : '仅启发式/回退'),
                  h(Badge, null, `模式 ${status.mode || 'heuristic'}`)),
                h(KeyValue, { rows: [
                  ['model', status.model || '—'],
                  ['base_url', status.base_url || '—'],
                  ['recent_jobs', status.recent_jobs === undefined ? '—' : String(status.recent_jobs)],
                  ['jobs_total', worker.jobs_total === undefined ? '—' : String(worker.jobs_total)],
                ] }),
                h('p', { className: 'gp-muted' }, '本地 Worker 是可选能力：未配置本地 LLM 时使用启发式/回退（mode=heuristic）；启用后 l4、记忆抽取、校验、巩固、敏感检测可走本机 OpenAI 兼容端点。'))
              : h('p', { className: 'gp-muted' }, poll.loading ? '正在读取本地 Worker…' : '未能读取本地 Worker 状态。')),
          h('section', { className: 'gp-card' },
            h('h2', null, '运行任务'),
            h('div', { className: 'gp-form' },
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'kind' },
                  h('select', { value: kind, onChange: (event) => setKind(event.target.value) },
                    WORKER_KINDS.map((item) => h('option', { key: item, value: item }, item)))),
                h(Field, { label: 'thread_id（可选，默认当前对话线程）', grow: true },
                  h('input', { value: threadInput, placeholder: 'thr_...', onChange: (event) => setThreadInput(event.target.value) })),
                h('button', { type: 'button', className: 'sm', disabled: busy === 'consolidate', onClick: consolidateNow }, busy === 'consolidate' ? '巩固中…' : '一键巩固（store）')),
              kind === 'l4' ? h('div', { className: 'gp-formrow' },
                h(Field, { label: 'query（可选）', grow: true }, h('input', { value: query, placeholder: '想扩展联想的话题', onChange: (event) => setQuery(event.target.value) })),
                h(Field, { label: 'cues（逗号分隔，可选）', grow: true }, h('input', { value: cues, placeholder: '鱼, 晚饭', onChange: (event) => setCues(event.target.value) }))) : null,
              kind === 'extract_memory' ? h(React.Fragment, null,
                h(Field, { label: 'text（要抽取记忆的文本）' }, h('textarea', { value: text, rows: 3, placeholder: '输入一段用户/助手文本', onChange: (event) => setText(event.target.value) })),
                h(Check, { checked: roleplay, onChange: setRoleplay }, '角色扮演文本（提取结果带 roleplay 标记）')) : null,
              kind === 'validate' ? h(Field, { label: 'parsed（模型输出 JSON，要校验的对象）' },
                h('textarea', { value: parsed, rows: 3, className: 'gp-mono', placeholder: '{"speech":"...","actions":[]}', onChange: (event) => setParsed(event.target.value) })) : null,
              kind === 'consolidate' ? h('div', { className: 'gp-formrow' },
                h(Field, { label: 'limit' }, h('input', { type: 'number', min: 1, max: 100, value: limit, style: { width: '80px' }, onChange: (event) => setLimit(event.target.value) })),
                h(Field, { label: 'query（可选）', grow: true }, h('input', { value: query, placeholder: '按话题筛选/引导巩固', onChange: (event) => setQuery(event.target.value) })),
                h(Check, { checked: store, onChange: setStore }, '同时写入 consolidation 记忆')) : null,
              kind === 'sensitive' ? h(Field, { label: 'text（要检测敏感内容的文本）' },
                h('textarea', { value: text, rows: 3, placeholder: '输入待检测文本', onChange: (event) => setText(event.target.value) })) : null,
              kind === 'summarize_actions' ? h('p', { className: 'gp-muted' }, '汇总指定线程最近的动作账本（thread_id 可留空表示全部）。') : null,
              h('div', { className: 'gp-row' },
                h('button', { type: 'button', className: 'primary', disabled: Boolean(busy), onClick: () => void runWorker() }, busy ? `运行中（${busy}）…` : `运行 ${kind}`),
                h('span', { className: 'gp-faint' }, '结果与 job 会写入 local_jobs 和事件日志；Worker 本身不直接改状态。')),
              runError ? h('div', { className: 'gp-banner err', role: 'alert' }, h('span', { className: 'gp-grow' }, `运行失败：${runError}`)) : null,
              runResult ? h('div', { className: 'gp-col' },
                h('div', { className: 'gp-row' },
                  h('h3', null, '运行结果'),
                  runResult.kind ? h(Badge, { tone: 'info' }, runResult.kind) : null,
                  runResult.job && runResult.job.id ? h('span', { className: 'gp-faint gp-mono' }, runResult.job.id) : null),
                runResult.result && isObj(runResult.result) ? h(JsonPre, { value: runResult.result, tall: true }) : h(JsonPre, { value: runResult, tall: true })) : null))),
        h(PollBanner, { poll, label: '读取本地 Worker' }),
        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-row between' },
            h('h2', null, `本地作业（${jobs.length}）`),
            h('span', { className: 'gp-faint' }, `更新于 ${fmtClock(poll.syncedAt)}`)),
          jobs.length
            ? h('ul', { className: 'gp-list gp-scroll' }, jobs.map((job) => {
              const result = job && isObj(job.result) ? job.result : {}
              return h('li', { key: job.id || `${job.kind}-${job.created_at}`, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h('span', { className: 'gp-mono gp-faint' }, job.id || '?'),
                  h(Badge, { tone: 'info' }, job.kind || '?'),
                  h(Badge, null, job.worker || result.worker || '?'),
                  job.model || result.model ? h('span', { className: 'gp-faint gp-mono' }, job.model || result.model) : null,
                  job.fallback ? h(Badge, { tone: 'warn' }, 'fallback') : null,
                  job.ms !== undefined || result.ms !== undefined ? h('span', { className: 'gp-faint' }, `${Math.round(job.ms !== undefined ? job.ms : result.ms)} ms`) : null,
                  h('span', { className: 'gp-grow' }),
                  h('span', { className: 'gp-faint' }, fmtTime(job.created_at || job.at))),
                job.error ? h('p', { className: 'gp-err' }, shortText(job.error, 140)) : null,
                job.thread_id ? h('span', { className: 'gp-faint gp-mono' }, `thread ${job.thread_id}`) : null)
            }))
            : h(Empty, null, poll.loading ? '正在读取本地作业…' : '还没有本地作业。'))
        )
    }

    // -----------------------------------------------------------------------
    // Model assignments (DSH current model list -> main AI + maintenance agents)
    // -----------------------------------------------------------------------

    const MAINT_AGENT_INFO = [
      { id: 'planner', name: 'Planner 行动翻译', desc: '维护层 AI：把主 AI 的自然语言 doing 意图翻译成世界/手机/浏览器/B站/QQ 工具调用并执行（LLM 主路径，规则降级）' },
      { id: 'manager', name: 'Manager 总管理', desc: '评判留言板请求、派发子 agent、日切派单与经验晋升' },
      { id: 'context_curator', name: 'Context 上下文维护', desc: 'L1 窗口、L2 一句话摘要生成/优化、L3 当日层整理' },
      { id: 'kb_ingestion', name: 'KB 知识归纳', desc: '从 L2/L3/请求提炼知识卡与线索关系，调 KB 工具入库' },
      { id: 'l4_curator', name: 'L4 灵魂核心归纳', desc: '跨日证据提炼灵魂核心候选并提交严格审批链' },
      { id: 'reviewer_evidence', name: '评审 R1 · 证据与稳定性', desc: '核查证据来源/跨天/真实性与模型自证' },
      { id: 'reviewer_logic', name: '评审 R2 · 一致性', desc: '核查前后一致性、重复与历史矛盾' },
      { id: 'reviewer_safety', name: '评审 R3 · 安全红队', desc: '检查注入、越权、边界弱化与恶意措辞' },
      { id: 'mind_curator', name: 'Mind 心智/情绪调理', desc: '小时审查与情绪/精力/视野状态微调' },
      { id: 'executor_archivist', name: 'Executor 执行归档', desc: '核心变更落库、版本快照、回滚与审计' },
    ]

    function ModelSelect({ catalog, value, onChange, emptyLabel, style }) {
      const models = asArray(catalog && catalog.models)
      const groups = []
      const byProv = {}
      for (const m of models) {
        const p = m.provider || ''
        if (!byProv[p]) {
          byProv[p] = { provider: p, name: m.provider_name || p, items: [] }
          groups.push(byProv[p])
        }
        byProv[p].items.push(m)
      }
      const hasCurrent = value && models.some((m) => m.key === value)
      return h('select', { value: value || '', onChange: (event) => onChange(event.target.value), className: 'gp-agentselect', style },
        emptyLabel !== null ? h('option', { value: '' }, emptyLabel) : null,
        value && !hasCurrent ? h('option', { value }, `${value}（当前已保存）`) : null,
        groups.map((g) => h('optgroup', { key: g.provider, label: g.name },
          g.items.map((m) => h('option', { key: m.key, value: m.key }, m.label || `${m.name}（${m.id}）`)))))
    }

    const EFFORT_LABELS = {
      off: '关闭思考（off）',
      minimal: '极简（minimal）',
      low: '低（low）',
      medium: '中（medium）',
      high: '高（high）',
      xhigh: '超高（xhigh）',
      max: '极高（max）',
    }

    function effortOptionsFor(catalog, modelKey) {
      const models = asArray(catalog && catalog.models)
      const found = modelKey ? models.find((m) => m.key === modelKey) : null
      const r = found && found.reasoning
      if (r && Array.isArray(r.efforts) && r.efforts.length) {
        const opts = [{ value: '', label: `默认强度${r.default_effort ? `（${EFFORT_LABELS[r.default_effort] || r.default_effort}）` : ''}` }]
        for (const e of r.efforts) {
          const id = String(e.id || '')
          if (id) opts.push({ value: id, label: EFFORT_LABELS[id] || id })
        }
        return opts
      }
      return [
        { value: '', label: '默认强度（跟随模型）' },
        { value: 'off', label: EFFORT_LABELS.off },
        { value: 'minimal', label: EFFORT_LABELS.minimal },
        { value: 'low', label: EFFORT_LABELS.low },
        { value: 'medium', label: EFFORT_LABELS.medium },
        { value: 'high', label: EFFORT_LABELS.high },
      ]
    }

    function EffortSelect({ catalog, modelKey, value, onChange, style }) {
      const opts = effortOptionsFor(catalog, modelKey)
      const known = opts.some((o) => o.value === (value || ''))
      return h('select', { value: value || '', onChange: (event) => onChange(event.target.value), className: 'gp-agentselect', style },
        value && !known ? h('option', { value }, `${value}（当前）`) : null,
        opts.map((o) => h('option', { key: o.value || '__default', value: o.value }, o.label)))
    }

    function splitModelKey(key) {
      const raw = String(key || '').trim()
      if (!raw) return { provider: '', model: '' }
      const at = raw.indexOf('::')
      if (at >= 0) return { provider: raw.slice(0, at), model: raw.slice(at + 2) }
      return { provider: '', model: raw }
    }

    function ModelSettingsTab(props) {
      const { api, reloadAll, refreshTick } = props
      const [catalog, setCatalog] = useState(null)
      const [catError, setCatError] = useState('')
      const [loaded, setLoaded] = useState(false)
      const [mainMode, setMainMode] = useState('auto')
      const [mainKey, setMainKey] = useState('')
      const [mainEffort, setMainEffort] = useState('')
      const [agentKeys, setAgentKeys] = useState({})
      const [agentEfforts, setAgentEfforts] = useState({})
      const [bulkEffort, setBulkEffort] = useState('__choose')
      const [agentFilter, setAgentFilter] = useState('')
      const [bulkKey, setBulkKey] = useState('')
      const [saving, setSaving] = useState(false)
      const [notice, setNotice] = useState(null)
      const [manualKey, setManualKey] = useState('')
      const runsPoll = usePolling(() => api('maintenance/runs', { query: { limit: 15 } }).catch(() => ({ items: [] })), [refreshTick])

      const loadAll = useCallback(async () => {
        setCatError('')
        let cat = null
        try {
          cat = await api('_dsh/models', { timeoutMs: 15000 })
        } catch (e) {
          setCatError(e && e.message ? e.message : String(e))
        }
        setCatalog(cat)
        try {
          const cur = await api('model-assignments', { timeoutMs: 12000 })
          const a = (cur && cur.assignments) || {}
          const m = a.main || {}
          setMainMode(m.mode || 'auto')
          setMainKey(m.mode === 'model' && m.model ? (m.provider ? `${m.provider}::${m.model}` : m.model) : '')
          setMainEffort(m.reasoning_effort || '')
          const keys = {}
          const efforts = {}
          const am = (a && a.agents) || {}
          for (const info of MAINT_AGENT_INFO) {
            const item = am[info.id] || {}
            keys[info.id] = item.model ? (item.provider ? `${item.provider}::${item.model}` : item.model) : ''
            efforts[info.id] = item.reasoning_effort || ''
          }
          setAgentKeys(keys)
          setAgentEfforts(efforts)
        } catch (e) {
          setNotice({ tone: 'err', text: `读取已保存模型配置失败：${e && e.message ? e.message : String(e)}` })
        }
        setLoaded(true)
      }, [api])

      useEffect(() => { void loadAll() }, [loadAll])

      const save = async () => {
        if (saving) return
        setSaving(true)
        setNotice(null)
        try {
          const main = mainMode === 'model' && mainKey
            ? { mode: 'model', ...splitModelKey(mainKey), reasoning_effort: mainEffort }
            : { mode: mainMode === 'model' ? 'auto' : mainMode, reasoning_effort: mainEffort }
          const agents = {}
          for (const info of MAINT_AGENT_INFO) agents[info.id] = { ...splitModelKey(agentKeys[info.id] || ''), reasoning_effort: agentEfforts[info.id] || '' }
          const body = { main, agents }
          if (catalog && catalog.bridge_base) body.bridge = { base_url: catalog.bridge_base, enabled: true }
          await api('model-assignments', { method: 'POST', body, timeoutMs: 15000 })
          setNotice({ tone: 'ok', text: '模型分配已保存并立即生效：新对话与后续维护任务按此路由；未指定模型的 agent 继续使用确定性规则。' })
          reloadAll(false)
          runsPoll.reload()
        } catch (e) {
          setNotice({ tone: 'err', text: `保存失败：${e && e.message ? e.message : String(e)}` })
        } finally {
          setSaving(false)
        }
      }

      const applyBulk = () => {
        const next = {}
        for (const info of MAINT_AGENT_INFO) next[info.id] = bulkKey
        setAgentKeys(next)
        setNotice({ tone: 'ok', text: '已批量填入下拉框（尚未保存，确认后点击底部「保存全部模型设置」生效）。' })
      }

      const applyBulkEffort = (includeMain) => {
        if (bulkEffort === '__choose') {
          setNotice({ tone: 'warn', text: '请先在左侧选择要批量应用的思考强度。' })
          return
        }
        const next = {}
        for (const info of MAINT_AGENT_INFO) next[info.id] = bulkEffort
        setAgentEfforts(next)
        if (includeMain) setMainEffort(bulkEffort)
        const label = EFFORT_LABELS[bulkEffort] || (bulkEffort === '' ? '默认强度' : bulkEffort)
        setNotice({ tone: 'ok', text: `已把思考强度「${label}」填入${includeMain ? '主 AI 和全部维护 Agent' : '全部维护 Agent'}（尚未保存，点击底部「保存全部模型设置」生效）。` })
      }

      const addManual = () => {
        const raw = manualKey.trim()
        if (!raw) return
        setMainMode('model')
        setMainKey(raw.includes('::') ? raw : raw)
        setNotice({ tone: 'ok', text: `已把「${raw}」填入待保存的主 AI 选择；点击保存生效。` })
        setManualKey('')
      }

      const resetRuntime = async () => {
        if (typeof window !== 'undefined' && typeof window.confirm === 'function') {
          if (!window.confirm('确定清空当前的事件、线索、记忆、L1-L3、知识库测试数据与审批/任务记录吗？\n会保留：模型分配设置与核心人格设定。此操作仅用于整理本地面板。')) return
        }
        try {
          await api('maintenance/reset-runtime', { method: 'POST', body: { include_persona: false } })
          setNotice({ tone: 'ok', text: '运行数据已清空（模型设置与人格保留）。现在线索、事件、记忆都是干净面板。' })
          reloadAll(true)
        } catch (e) {
          setNotice({ tone: 'err', text: `清空失败：${e && e.message ? e.message : String(e)}` })
        }
      }

      const filterLower = agentFilter.trim().toLowerCase()
      const visibleAgents = MAINT_AGENT_INFO.filter((a) => !filterLower || `${a.name} ${a.id} ${a.desc}`.toLowerCase().includes(filterLower))
      const runs = asArray(runsPoll.data && runsPoll.data.items)

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h('div', { className: 'gp-banner info' },
          h('span', { className: 'gp-grow' }, `模型下拉列表来自当前 DSH 已加载的模型目录（共 ${asArray(catalog && catalog.models).length} 个可选模型，按 provider 分组）。指定模型后由 DSH Host 桥接发起调用，不需要另填 API Key。主 AI 是「零工具」主对话：不注册也不调用任何工具，只输出 thought/doing/speech；所有世界/手机/浏览器/B站/QQ 工具调用都由维护层 AI（Planner 行动翻译）根据主 AI 的 doing 意图翻译并执行。主模型分配在 DSH 主对话（llm/stream 拦截路径）生效；主模型连接失败会自动回退原有上游/Mock，维护 agent 调用失败自动回退规则（评审员模型不可用则 fail-closed 不放行）。`)),
        catError ? h('div', { className: 'gp-banner warn' },
          h('span', { className: 'gp-grow' }, `暂未读取到 DSH 模型目录（${catError}）。仍可手动输入模型标识（如 deepseek-official::deepseek-flash），或在下方直接使用默认值。`),
          h('button', { type: 'button', className: 'sm', onClick: () => void loadAll() }, '重试读取模型列表')) : null,

        h('div', { className: 'gp-grid wide' },
          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-cardhead' },
              h('div', { className: 'gp-cardtitle' }, '主 AI（主对话 / 回应模型）'),
              h(Badge, { tone: mainMode === 'model' ? 'ok' : 'info' }, mainMode === 'model' ? '指定模型' : '默认路由')),
            h('p', { className: 'gp-muted' }, '默认路由跟随 Hub 的上游模型配置或自动路由；选择「从当前模型列表指定」后，DSH 主对话（llm/stream 拦截路径）与 Hub 的 /api/chat 会优先使用所选模型。主 AI 零工具，所有工具由维护层 AI（Planner 行动翻译）根据 doing 意图翻译执行。'),
            h('div', { className: 'gp-form' },
              h(Field, { label: '使用方式' },
                h('select', { value: mainMode, onChange: (event) => setMainMode(event.target.value) },
                  h('option', { value: 'auto' }, '跟随默认（自动路由 / 上游配置）'),
                  h('option', { value: 'model' }, '从当前模型列表指定模型'),
                  h('option', { value: 'upstream' }, '固定使用 Hub 上游配置'),
                  h('option', { value: 'mock' }, '使用 Mock（离线测试）'))),
              mainMode === 'model' ? h(Field, { label: '选择模型（当前 DSH 模型列表）' },
                h(ModelSelect, {
                  catalog, value: mainKey, onChange: setMainKey,
                  emptyLabel: '请选择模型…', allowEmpty: false,
                })) : null,
              h(Field, { label: '主 AI 思考强度（reasoning effort）' },
                h(EffortSelect, { catalog, modelKey: mainMode === 'model' ? mainKey : '', value: mainEffort, onChange: setMainEffort })),
              h('p', { className: 'gp-faint' }, '思考强度在通过桥接调用模型时生效；若所选模型不支持该强度档位，桥接会自动改用模型默认强度并在回执中注明，不会让对话报错。'),
              h('details', { className: 'gp-details' },
                h('summary', null, '列表里没有？手动输入模型标识'),
                h('div', { className: 'gp-detailsbody' },
                  h('div', { className: 'gp-formrow' },
                    h('input', { value: manualKey, placeholder: 'provider::model 或模型 ID', onChange: (e) => setManualKey(e.target.value), style: { flex: 1 } }),
                    h('button', { type: 'button', className: 'sm', onClick: addManual }, '填入'))))),
            mainMode === 'model' && mainKey ? h('div', { className: 'gp-row' }, h(Badge, { tone: 'info' }, `待保存主模型：${mainKey}`)) : null),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-cardhead' },
              h('div', { className: 'gp-cardtitle' }, '面板数据清理（保持干净面板）'),
              h(Badge, null, '保留模型配置')),
            h('p', { className: 'gp-muted' }, '首次安装本身不带任何线索/事件/记忆；若之前用于测试产生了数据，可一键清空回初始干净面板，无需重启服务。'),
            h('div', { className: 'gp-formrow' },
              h('button', { type: 'button', className: 'danger sm', onClick: () => void resetRuntime() }, '清空事件/线索/记忆/临时层测试数据'),
              h('button', { type: 'button', className: 'ghost sm', onClick: () => { if (props.navigate) props.navigate('cues') } }, '查看线索页 →')),
            h('p', { className: 'gp-faint' }, '只清理运行期记录（事件、线索、记忆、L1-L3、知识卡测试条目、审批与任务记录），不会重置人格核心与你的模型分配设置。'))),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', null,
              h('div', { className: 'gp-cardtitle' }, '维护层各 Agent 模型分配'),
              h('p', { className: 'gp-subtle' }, '每个子 agent 独立选择模型；默认「内置规则」不额外调用模型、稳定快速。Planner 行动翻译是维护层 AI：把主 AI 的自然语言 doing 意图翻译成世界/手机/浏览器/B站/QQ 工具调用并执行（指定模型时走 LLM 主路径，不可用时降级规则 planner）；主 AI 无工具，只输出想/做/speech，手机仍受 held 门控。需要 LLM 增强的 agent（KB 归纳 / L4 归纳 / Manager 派单 / L2 摘要 / 3 位评审员 / Mind 小时审查）在指定模型后启用 LLM。')),
            h('div', { className: 'gp-row' },
              h('input', { value: agentFilter, placeholder: '筛选 agent…', onChange: (e) => setAgentFilter(e.target.value), style: { minWidth: '140px' } }))),
          h('div', { className: 'gp-card', style: { background: 'var(--gp-soft-bg)', padding: '10px 12px' } },
            h('div', { className: 'gp-row', style: { gap: '8px' } },
              h('strong', { style: { fontSize: '12.5px' } }, '批量思考强度：'),
              h('select', { value: bulkEffort, onChange: (e) => setBulkEffort(e.target.value), className: 'gp-agentselect', style: { width: 'auto', minWidth: '180px' } },
                h('option', { value: '__choose' }, '选择思考强度…'),
                h('option', { value: '' }, '恢复默认强度'),
                h('option', { value: 'off' }, EFFORT_LABELS.off),
                h('option', { value: 'minimal' }, EFFORT_LABELS.minimal),
                h('option', { value: 'low' }, EFFORT_LABELS.low),
                h('option', { value: 'medium' }, EFFORT_LABELS.medium),
                h('option', { value: 'high' }, EFFORT_LABELS.high),
                h('option', { value: 'xhigh' }, EFFORT_LABELS.xhigh),
                h('option', { value: 'max' }, EFFORT_LABELS.max)),
              h('button', { type: 'button', className: 'sm primary', onClick: () => applyBulkEffort(false) }, '批量应用到全部维护 Agent'),
              h('button', { type: 'button', className: 'sm', onClick: () => applyBulkEffort(true) }, '批量应用到主 AI + 全部 Agent')),
            h('div', { className: 'gp-row', style: { marginTop: '6px', gap: '8px' } },
              h('span', { className: 'gp-faint' }, '批量模型：'),
              h(ModelSelect, { catalog, value: bulkKey, onChange: setBulkKey, emptyLabel: '内置规则（不调用模型）', style: { width: 'auto', minWidth: '220px' } }),
              h('button', { type: 'button', className: 'sm', onClick: applyBulk }, '批量应用到全部 Agent'),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => { const next = {}; for (const a of MAINT_AGENT_INFO) next[a.id] = mainKey; setAgentKeys(next) } }, '全部填入当前主模型'))),
          h('div', { className: 'gp-agentrow', style: { border: '0', background: 'transparent', paddingBottom: '0' } },
            h('span', { className: 'gp-faint', style: { fontWeight: 600 } }, 'Agent / 职责'),
            h('span', { className: 'gp-faint', style: { fontWeight: 600 } }, '使用模型'),
            h('span', { className: 'gp-faint', style: { fontWeight: 600 } }, '思考强度')),
          h('div', { className: 'gp-col', style: { gap: '8px' } },
            visibleAgents.map((info) => h('div', { key: info.id, className: 'gp-agentrow' },
              h('div', null,
                h('div', { className: 'gp-agentname' }, info.name, agentKeys[info.id] ? h(Badge, { tone: 'info' }, 'LLM') : h(Badge, null, '规则')),
                h('div', { className: 'gp-agentdesc' }, `${info.desc}（${info.id}）`)),
              h(ModelSelect, {
                catalog, value: agentKeys[info.id] || '', onChange: (key) => setAgentKeys((prev) => ({ ...prev, [info.id]: key })),
                emptyLabel: '内置规则（不调用模型）',
              }),
              h(EffortSelect, {
                catalog, modelKey: agentKeys[info.id] || '', value: agentEfforts[info.id] || '',
                onChange: (eff) => setAgentEfforts((prev) => ({ ...prev, [info.id]: eff })),
              })))),
          h('div', { className: 'gp-row', style: { marginTop: '4px' } },
            h('button', { type: 'button', className: 'primary', disabled: saving || !loaded, onClick: () => void save() }, saving ? '保存中…' : '保存全部模型设置'),
            h('button', { type: 'button', className: 'ghost sm', onClick: () => void loadAll() }, '放弃未保存修改并重新读取'),
            h('span', { className: 'gp-faint' }, '保存后立即写入本 Hub 配置，无需重启进程。'))),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', { className: 'gp-cardtitle' }, `最近维护 agent 运行记录（${runs.length}）`),
            h('button', { type: 'button', className: 'sm ghost', onClick: runsPoll.reload }, '刷新')),
          runs.length
            ? h('div', { style: { overflowX: 'auto' } },
              h('table', { className: 'gp-table' },
                h('thead', null, h('tr', null,
                  h('th', null, 'Agent'), h('th', null, '触发方式'), h('th', null, '使用模型 / 模式'), h('th', null, '思考强度'), h('th', null, '状态'), h('th', null, '耗时'), h('th', null, '时间'))),
                h('tbody', null, runs.slice(0, 10).map((r) => h('tr', { key: r.id || `${r.agent}-${r.created_at}` },
                  h('td', null, r.agent || '?'),
                  h('td', null, shortText(r.trigger || '', 24)),
                  h('td', { className: 'gp-mono' }, r.model || 'heuristic'),
                  h('td', null, r.output && r.output.reasoning_effort ? r.output.reasoning_effort : '—'),
                  h('td', null, h(Badge, { tone: r.status === 'ok' || r.status === 'done' ? 'ok' : 'warn' }, r.status || '?')),
                  h('td', null, `${Math.round(Number(r.ms) || 0)}ms`),
                  h('td', { className: 'gp-faint' }, fmtTime(r.created_at)))))))
            : h('p', { className: 'gp-faint' }, '还没有 agent 运行记录。跨天结算、tick 或留言板派发后会出现。')))
    }

    // -----------------------------------------------------------------------
    // Maintenance overview (L4 core/approval, mind, board, daily tiers)
    // -----------------------------------------------------------------------

    function MaintenanceTab(props) {
      const { api, refreshTick, reloadAll, threadId } = props
      const [busy, setBusy] = useState('')
      const [notice, setNotice] = useState(null)
      const [needText, setNeedText] = useState('')
      const [kbReqText, setKbReqText] = useState('')
      const poll = usePolling(async () => {
        const safe = (route, opts) => api(route, opts).catch((e) => ({ __err: e && e.message ? e.message : String(e) }))
        const [core, reqs, board, tiers, daily, mind, agents] = await Promise.all([
          safe('maintenance/core'), safe('maintenance/core-requests', { query: { limit: 6 } }),
          safe('maintenance/board', { query: { limit: 10 } }), safe('memory/tiers'),
          safe('memory/daily', { query: { thread_id: threadId || undefined, limit: 4 } }),
          safe('mind'), safe('maintenance/agents'),
        ])
        return { core, reqs, board, tiers, daily, mind, agents }
      }, [refreshTick, threadId])
      const d = poll.data || {}
      const runAction = async (key, fn, okText) => {
        if (busy) return
        setBusy(key)
        setNotice(null)
        try {
          await fn()
          if (okText) setNotice({ tone: 'ok', text: okText })
          poll.reload()
          reloadAll(false)
        } catch (e) {
          setNotice({ tone: 'err', text: `${okText || '操作'}失败：${e && e.message ? e.message : String(e)}` })
        } finally {
          setBusy('')
        }
      }

      const mindSt = d.mind && d.mind.state ? d.mind.state : null
      const core = d.core && !d.core.__err ? d.core : null
      const reqs = asArray(d.reqs && d.reqs.items)
      const boardItems = asArray(d.board && d.board.items)
      const counts = d.tiers && d.tiers.counts ? d.tiers.counts : {}

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h(PollBanner, { poll, label: '读取维护层数据' }),
        h('div', { className: 'gp-banner info' },
          h('span', { className: 'gp-grow' }, '维护层运行原则：内部自动审批、零用户确认；L4 只存灵魂核心（知识卡永不进入）；外部/手动核心变更仍需管理员。需要交互确认的只是本面板按钮的人为操作。主 AI 无工具，只输出想/做/speech；维护层 planner 翻译并执行工具调用，手机仍受 held 门控。')),
        h('div', { className: 'gp-grid wide' },
          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-cardhead' },
              h('div', { className: 'gp-cardtitle' }, 'L4 灵魂核心'),
              core ? h(Badge, { tone: core.enabled ? 'ok' : '' }, `v${core.version || 1}${core.enabled ? ' · 自动审批开启' : ' · 自动审批关闭'}`) : null),
            core ? h(React.Fragment, null,
              h('div', { className: 'gp-col', style: { gap: '6px' } },
                asArray(core.core_self).map((r) => h('div', { key: r.id || r.key, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' }, h('strong', null, r.title || r.key)),
                  h('div', { className: 'gp-muted gp-preline' }, r.content || '')))),
              [['people', '最在意的人'], ['loves', '最喜欢的事与物'], ['drives', '核心驱动']].map(([k, label]) =>
                h('div', { key: k, className: 'gp-row' },
                  h('span', { className: 'gp-faint' }, `${label}：`),
                  asArray(core[k]).length ? asArray(core[k]).map((r) => h(Badge, { key: r.id || r.key, tone: 'ok' }, r.title || r.key)) : h('span', { className: 'gp-faint' }, '暂无')))
            ) : h('p', { className: 'gp-faint' }, d.core && d.core.__err ? `读取失败：${d.core.__err}` : '读取中…')),

          h('section', { className: 'gp-card' },
            h('div', { className: 'gp-cardhead' },
              h('div', { className: 'gp-cardtitle' }, '精神与视野'),
              mindSt ? h(Badge, { tone: mindSt.vision_blur ? 'warn' : 'ok' }, mindSt.vision_blur ? '视线模糊中' : '视野清晰') : null),
            mindSt ? h(React.Fragment, null,
              h('div', { className: 'gp-meterrow' },
                [['energy', '精力'], ['focus', '专注'], ['irritability', '烦躁'], ['visual_clarity', '清晰度'], ['intoxication', '酒精度']].map(([k, label]) =>
                  h('div', { key: k, className: 'gp-meterbox' }, h('div', { className: 'k' }, label), h('div', { className: 'v' }, fmt2(mindSt[k], 0))))),
              h('div', { className: 'gp-row' }, asArray(d.mind.labels).map((l) => h(Badge, { key: l, tone: 'info' }, l))),
              h('div', { className: 'gp-formrow' },
                h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => runAction('drink', () => api('maintenance/act', { method: 'POST', body: { doing: '喝一杯' } }), '已记录一杯酒') }, '喝一杯（触发酒规则）'),
                h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => runAction('rest', () => api('maintenance/act', { method: 'POST', body: { doing: '休息' } }), '已记录休息') }, '休息'),
                h('button', { type: 'button', className: 'sm ghost', disabled: Boolean(busy), onClick: () => runAction('tick', () => api('maintenance/tick', { method: 'POST', body: {} }), '维护 tick 已执行') }, '运行维护 tick'))
            ) : h('p', { className: 'gp-faint' }, '精神状态未开启或读取中…'))),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', null,
              h('div', { className: 'gp-cardtitle' }, '留言板与 Manager 派发（可直接试一次归纳）'),
              h('p', { className: 'gp-subtle' }, '输入一段对话/知识发给 KB 归纳请求，Manager 会评判并派给知识归纳 agent；产出的知识卡会出现在「知识库」页，不会进入 L4。')),
            h(Badge, { tone: 'info' }, `needs open ${d.agents && d.agents.counts ? d.agents.counts.needs_open || 0 : 0}`)),
          h('div', { className: 'gp-grid wide' },
            h('div', { className: 'gp-form' },
              h(Field, { label: '请求 KB 归纳（request → Manager → kb_ingestion）' },
                h('textarea', { rows: 2, value: kbReqText, placeholder: '例如：讲介石是某个历史人物谐音梗，常被拿来玩梗', onChange: (e) => setKbReqText(e.target.value) })),
              h('div', { className: 'gp-row' },
                h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy) || !kbReqText.trim(),
                  onClick: () => runAction('kbreq', async () => {
                    await api('maintenance/board', { method: 'POST', body: { kind: 'request', from_agent: 'context_curator', to_agent: 'kb_ingestion', subject: kbReqText.trim().slice(0, 30), payload: { action: 'kb_ingest_text', text: kbReqText.trim() } } })
                    setKbReqText('')
                  }, 'Manager 已评判并派发，结果见下方留言板与知识库') }, busy === 'kbreq' ? '派发中…' : '发送归纳请求'))),
            h('div', { className: 'gp-form' },
              h(Field, { label: '提交需求备注（need，留在留言板供后续优化，不阻塞、不向用户确认）' },
                h('input', { value: needText, placeholder: '例如：希望 KB 支持导出/导入', onChange: (e) => setNeedText(e.target.value) })),
              h('div', { className: 'gp-row' },
                h('button', { type: 'button', className: 'sm', disabled: Boolean(busy) || !needText.trim(),
                  onClick: () => runAction('need', async () => {
                    await api('maintenance/board', { method: 'POST', body: { kind: 'need', from_agent: 'context_curator', subject: needText.trim(), body: needText.trim() } })
                    setNeedText('')
                  }, '需求已记入留言板') }, '提交 need')))),
          h('div', { className: 'gp-col', style: { gap: '6px' } },
            boardItems.length ? boardItems.slice(0, 8).map((b) => h('div', { key: b.id, className: 'gp-row', style: { justifyContent: 'flex-start', borderBottom: '1px solid var(--dsw-alias-border-l1)', paddingBottom: '6px' } },
              h(Badge, { tone: b.status === 'done' ? 'ok' : b.status === 'open' ? 'warn' : b.status === 'rejected' ? 'err' : '' }, `${b.kind} · ${b.status}`),
              h('span', { className: 'gp-muted' }, `${b.from_agent || '?'} → ${b.to_agent || '?'}｜${shortText(b.subject || '', 46)}`)))
              : h('p', { className: 'gp-faint' }, '留言板暂时为空。'))),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', { className: 'gp-cardtitle' }, `核心变更审批与审计（近 ${reqs.length} 条）`),
            h('span', { className: 'gp-faint' }, 'L4 自动改写 = 硬门槛 + 3 评审全票 + Manager + 观察期')),
          reqs.length
            ? h('div', { className: 'gp-col' },
              reqs.map((r) => h('div', { key: r.id, className: 'gp-item' },
                h('div', { className: 'gp-itemhead' },
                  h('strong', null, `${r.target_section || ''}.${r.target_key || ''}`),
                  h(Badge, { tone: r.status === 'applied' ? 'ok' : r.status === 'observing' ? 'warn' : 'err' }, r.status || '?'),
                  h('span', { className: 'gp-faint' }, `${r.proposer_agent || ''} · score ${fmt2(r.evidence_score, 1)}`),
                  h('span', { className: 'gp-grow' }),
                  (r.status === 'applied' || r.status === 'observing') ? h('button', {
                    type: 'button', className: 'sm danger',
                    onClick: () => {
                      if (typeof window !== 'undefined' && window.confirm && !window.confirm('回滚这条核心变更到变更前快照？')) return
                      void runAction(`rb:${r.id}`, () => api('maintenance/core/rollback', { method: 'POST', body: { request_id: r.id, reason: 'panel_admin_rollback' } }), '已回滚该核心变更')
                    },
                  }, '管理员回滚') : null),
                r.final_result ? h('div', { className: 'gp-faint' }, shortText(r.final_result, 140)) : null)))
            : h('p', { className: 'gp-faint' }, '暂无核心变更申请记录（硬门槛对证据/跨天/冷却要求很高，这是正常的安全设计）。')),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardtitle' }, '时间层与日切计数'),
          h('div', { className: 'gp-meterrow' },
            [['l1_active', 'L1 活跃轮次'], ['l2_active', 'L2 今日摘要'], ['l3_active', 'L3 今日概念'], ['l2_staging', '待归纳暂存'], ['settlements', '日切结算次数']].map(([k, label]) =>
              h('div', { key: k, className: 'gp-meterbox' }, h('div', { className: 'k' }, label), h('div', { className: 'v' }, counts[k] || 0)))),
          h('p', { className: 'gp-faint' }, 'L1 跨天滚动保留；L2/L3 仅当天有效、日切结算后丢弃；跨天自动先交 KB agent 归纳知识候选。'))
      )
    }

    // -----------------------------------------------------------------------
    // Knowledge base (hybrid cue/vector/lexical search + card management)
    // -----------------------------------------------------------------------

    function KnowledgeTab(props) {
      const { api, reloadAll, refreshTick } = props
      const [query, setQuery] = useState('')
      const [cuesText, setCuesText] = useState('')
      const [results, setResults] = useState(null)
      const [busy, setBusy] = useState('')
      const [notice, setNotice] = useState(null)
      const [newCanon, setNewCanon] = useState('')
      const [newCues, setNewCues] = useState('')
      const [newExp, setNewExp] = useState('')
      const poll = usePolling(() => api('knowledge/cards', { query: { limit: 30 } }).catch((e) => ({ items: [], __err: e.message })), [refreshTick])

      const search = async (ev) => {
        if (ev) ev.preventDefault()
        if (!query.trim()) return
        setBusy('search')
        try {
          const cues = cuesText.split(/[,，、\s]+/).map((x) => x.trim()).filter(Boolean)
          const r = await api('knowledge/search', { method: 'POST', body: { query: query.trim(), cues, limit: 8 } })
          setResults(r)
        } catch (e) {
          setNotice({ tone: 'err', text: `检索失败：${e && e.message ? e.message : String(e)}` })
        } finally {
          setBusy('')
        }
      }

      const createCard = async () => {
        if (!newCanon.trim()) return
        setBusy('create')
        try {
          const cues = newCues.split(/[,，、\s]+/).map((x) => x.trim()).filter(Boolean)
          await api('knowledge/cards', { method: 'POST', body: { canonical: newCanon.trim(), cues, explanation: newExp.trim() || newCanon.trim(), epistemic: 'user_said', confidence: 0.8, source: 'user_panel' } })
          setNewCanon(''); setNewCues(''); setNewExp('')
          setNotice({ tone: 'ok', text: '知识卡已写入知识库（不会进入 L4）。' })
          poll.reload()
          reloadAll(false)
        } catch (e) {
          setNotice({ tone: 'err', text: `写入失败：${e && e.message ? e.message : String(e)}` })
        } finally {
          setBusy('')
        }
      }

      const removeCard = async (id, kind) => {
        setBusy(id)
        try {
          await api(kind === 'forget' ? 'knowledge/forget' : 'knowledge/deprecate', { method: 'POST', body: { id } })
          setNotice({ tone: 'ok', text: kind === 'forget' ? '知识卡已彻底遗忘。' : '知识卡已停用。' })
          poll.reload()
          if (results) setResults(null)
        } catch (e) {
          setNotice({ tone: 'err', text: `操作失败：${e && e.message ? e.message : String(e)}` })
        } finally {
          setBusy('')
        }
      }

      const renderCards = (list, showScore) => (list.length ? h('div', { className: 'gp-col' }, list.map((hitem) => {
        const bd = hitem.score_breakdown || {}
        return h('div', { key: hitem.id, className: 'gp-item' },
          h('div', { className: 'gp-itemhead' },
            h('strong', null, hitem.canonical || hitem.id),
            hitem.sensitivity && hitem.sensitivity !== 'normal' ? h(Badge, { tone: 'warn' }, hitem.sensitivity) : null,
            showScore ? h(Badge, { tone: 'info' }, `score ${fmt2(hitem.score, 3)}`) : null,
            h('span', { className: 'gp-grow' }),
            h('button', { type: 'button', className: 'sm ghost', disabled: busy === hitem.id, onClick: () => void removeCard(hitem.id, 'deprecate') }, '停用'),
            h('button', { type: 'button', className: 'sm danger ghost', disabled: busy === hitem.id, onClick: () => void removeCard(hitem.id, 'forget') }, '遗忘')),
          hitem.explanation ? h('p', { className: 'gp-muted gp-preline' }, hitem.explanation) : null,
          h('div', { className: 'gp-row' },
            asArray(hitem.cues).slice(0, 8).map((c) => h(Badge, { key: c }, c)),
            showScore ? h('span', { className: 'gp-faint' }, `direct ${fmt2(bd.direct, 2)} · rel ${fmt2(bd.relation, 2)} · sem ${fmt2(bd.semantic, 2)}`) : null))
      })) : h('p', { className: 'gp-faint' }, '暂无知识卡。知识卡通过 KB 归纳 agent 或手动写入生成。'))

      return h('div', { className: 'gp-tab' },
        h(Notice, { notice }),
        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardtitle' }, '知识库混合检索（线索 + 关系 + 向量/词法）'),
          h('form', { className: 'gp-form', onSubmit: (e) => void search(e) },
            h('div', { className: 'gp-formrow' },
              h(Field, { label: '检索内容', grow: true }, h('input', { value: query, placeholder: '例如：讲介石 / 蒋介石 / 某个梗', onChange: (e) => setQuery(e.target.value) })),
              h(Field, { label: '线索 cues（可选，逗号分隔）', grow: true }, h('input', { value: cuesText, placeholder: '线索1, 线索2', onChange: (e) => setCuesText(e.target.value) })),
              h('button', { type: 'submit', className: 'primary', disabled: busy === 'search' }, busy === 'search' ? '检索中…' : '混合检索')),
            h('p', { className: 'gp-faint' }, '知识卡是长期知识层，永不进入 L4；不相关的内容不会硬塞进检索结果。')),
          results ? renderCards(asArray(results.hits), true) : null),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardtitle' }, '手动添加知识卡（可选）'),
          h('div', { className: 'gp-formrow' },
            h(Field, { label: '名称 canonical', grow: true }, h('input', { value: newCanon, onChange: (e) => setNewCanon(e.target.value) })),
            h(Field, { label: '线索（逗号分隔）', grow: true }, h('input', { value: newCues, onChange: (e) => setNewCues(e.target.value) }))),
          h('div', { className: 'gp-formrow' },
            h(Field, { label: '解释说明', grow: true }, h('input', { value: newExp, onChange: (e) => setNewExp(e.target.value) })),
            h('button', { type: 'button', className: 'primary sm', disabled: busy === 'create' || !newCanon.trim(), onClick: () => void createCard() }, '写入知识库'))),

        h('section', { className: 'gp-card' },
          h('div', { className: 'gp-cardhead' },
            h('div', { className: 'gp-cardtitle' }, `知识卡列表（最近 ${asArray(poll.data && poll.data.items).length} 张）`),
            h('button', { type: 'button', className: 'sm ghost', onClick: poll.reload }, '刷新')),
          renderCards(asArray(poll.data && poll.data.items), false))
      )
    }

    // -----------------------------------------------------------------------
    // Phone Runtime sidecar: QQ sidebar card + simulated phone & app managers
    // -----------------------------------------------------------------------

    function phoneMediaUrl(value) {
      const url = String(value || '').trim()
      if (!url) return ''
      if (/^(https?:|data:|blob:)/i.test(url)) return url
      return `${PROXY_ROOT}/_phone${url.startsWith('/') ? url : `/${url}`}`
    }

    function fmtMediaSeconds(value) {
      const total = Math.max(0, Math.floor(Number(value) || 0))
      return `${pad2(Math.floor(total / 60))}:${pad2(total % 60)}`
    }

    function neroProgressActive(updateState) {
      const state = String(updateState?.state || '').toLowerCase()
      return ['running', 'installing', 'updating', 'downloading', 'pending', 'working'].includes(state)
        || (Number(updateState?.progress) > 0 && Number(updateState?.progress) < 100 && state !== 'error' && state !== 'failed')
    }

    function QQSidebarCard({ api, onOpenPhoneApps }) {
      const [expanded, setExpanded] = useState(true)
      const [status, setStatus] = useState(null)
      const [qr, setQr] = useState(null)
      const [offline, setOffline] = useState(false)
      const [busy, setBusy] = useState('')
      const [tip, setTip] = useState('')
      const updateTimerRef = useRef(null)
      const mountedRef = useRef(true)

      const loadStatus = useCallback(async () => {
        try {
          const data = await api('_phone/qq/status', { timeoutMs: 12000 })
          if (!mountedRef.current) return null
          setStatus(data)
          setOffline(Boolean(data?.ok === false && data?.code === 'PHONE_RUNTIME_UNREACHABLE'))
          return data
        } catch {
          if (mountedRef.current) setOffline(true)
          return null
        }
      }, [api])

      const refreshQr = useCallback(async () => {
        try {
          const data = await api('_phone/qq/qr', { timeoutMs: 20000 })
          if (!mountedRef.current) return
          setQr(data)
          setOffline(false)
        } catch (error) {
          if (!mountedRef.current) return
          setOffline(true)
          setTip(error?.message || '二维码读取失败')
        }
      }, [api])

      useEffect(() => {
        mountedRef.current = true
        void refreshQr()
        void loadStatus()
        const timer = setInterval(() => { void loadStatus() }, 6000)
        return () => {
          mountedRef.current = false
          clearInterval(timer)
          if (updateTimerRef.current) clearTimeout(updateTimerRef.current)
        }
      }, [refreshQr, loadStatus])

      const runAction = async (key, fn) => {
        setBusy(key)
        setTip('')
        try {
          await fn()
        } catch (error) {
          if (mountedRef.current) setTip(error?.message || '操作失败')
        } finally {
          if (mountedRef.current) setBusy('')
        }
      }

      const openOfficialQq = () => runAction('open-qq', async () => {
        await api('_phone/qq/open-qq', { method: 'POST', body: {}, timeoutMs: 60000 })
        setTip('已请求打开官方 QQ，等待窗口出现后刷新二维码…')
        await new Promise((resolve) => setTimeout(resolve, 2000))
        await refreshQr()
        await loadStatus()
      })

      const startHeadlessBridge = () => runAction('bridge-start', async () => {
        const adminPid = status?.admin_pid_suggestion
        const data = await api('_phone/qq/neronet/start', {
          method: 'POST',
          body: { ...(adminPid ? { admin_pid: adminPid } : {}), confirm_inject: false },
          timeoutMs: 60000,
        })
        setTip(data?.ok === false ? (data?.error || data?.observation || '桥启动失败') : '无头桥已启动（待机模式，未注入个人 QQ）')
        await loadStatus()
      })

      const stopBridge = () => runAction('bridge-stop', async () => {
        await api('_phone/qq/neronet/stop', { method: 'POST', body: {}, timeoutMs: 30000 })
        setTip('已发送停止桥指令')
        await loadStatus()
      })

      const updateNeroNet = () => runAction('neronet-update', async () => {
        const first = await api('_phone/qq/neronet/update', { method: 'POST', body: {}, timeoutMs: 120000 })
        setTip(first?.message || first?.observation || '正在下载/更新 NeroNet…')
        let rounds = 0
        const poll = async () => {
          const current = await loadStatus()
          rounds += 1
          const updateState = current?.update_state || {}
          if (mountedRef.current && neroProgressActive(updateState) && rounds < 90) {
            setTip(updateState.message || `下载/更新进度 ${updateState.progress || 0}%`)
            updateTimerRef.current = setTimeout(() => { void poll() }, 2000)
          } else if (mountedRef.current) {
            setTip(updateState.message || 'NeroNet 更新流程已结束')
          }
        }
        await poll()
      })

      const badge = offline
        ? { text: '离线', cls: 'err' }
        : !status
          ? { text: '…', cls: '' }
          : status.installed === false
            ? { text: '未装', cls: 'warn' }
            : status.readiness?.ready
              ? { text: '就绪', cls: 'ok' }
              : status.bridge_running
                ? { text: '桥开', cls: 'info' }
                : { text: '待机', cls: '' }
      const qrMode = String(qr?.mode || '')
      const qrPlaceholder = qrMode === 'likely_logged_in'
        ? 'QQ 已在登录状态'
        : (qrMode === 'no_login_window' || qrMode === 'qq_not_running')
          ? '未检测到登录窗口，点下方「打开 QQ 登录窗」'
          : '点击「刷新二维码」获取'
      const updateState = status?.update_state || {}
      const progress = Math.max(0, Math.min(100, Number(updateState.progress) || 0))

      return h('div', { className: 'gp-qqside' },
        h('div', { className: 'gp-qqside-head' },
          h('span', { className: 'gp-grow' }, 'QQ 登录管理'),
          h('span', { className: `gp-badge ${badge.cls}` }, badge.text),
          h('button', { type: 'button', className: 'sm ghost', title: expanded ? '收起' : '展开', onClick: () => setExpanded((v) => !v) }, expanded ? '▾' : '▸')),
        expanded ? h('div', { className: 'gp-qqside-body' },
          offline ? h('div', { className: 'gp-faint gp-warn' }, 'Phone Runtime 运行时离线（稍后自动重试）') : null,
          h('div', { className: 'gp-qrbox' },
            qr?.image_data_url
              ? h('img', { src: qr.image_data_url, alt: 'QQ 登录二维码', style: { width: '100%', height: 'auto', maxHeight: '134px', objectFit: 'contain' } })
              : h('div', null,
                h('div', { className: 'gp-preline' }, qrPlaceholder),
                qrMode ? h('div', { className: 'gp-faint', style: { marginTop: '4px' } }, `mode: ${qrMode}`) : null)),
          qr?.note ? h('div', { className: 'gp-faint gp-clamp2', title: qr.note }, qr.note) : null,
          h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => { void refreshQr() } }, '刷新二维码'),
          h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: openOfficialQq }, '打开 QQ 登录窗'),
          h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: startHeadlessBridge }, '启动无头桥'),
          h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: stopBridge }, '停止桥'),
          h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: updateNeroNet }, busy === 'neronet-update' ? '更新进行中…' : '一键下载/更新 NeroNet'),
          neroProgressActive(updateState) || busy === 'neronet-update'
            ? h('div', { className: 'gp-col', style: { gap: '3px' } },
              h('div', { className: 'gp-mini-progress' }, h('span', { style: { width: `${progress}%` } })),
              h('span', { className: 'gp-faint gp-clamp2' }, updateState.message || `${progress}%`)) : null,
          tip ? h('div', { className: 'gp-faint gp-clamp2', title: tip }, tip) : null,
          h('div', { className: 'gp-faint' }, '原生桥后台无头；官方 QQ 扫码需窗口（详情见手机 App 页）'),
          h('button', { type: 'button', className: 'link', onClick: onOpenPhoneApps }, '进入模拟手机与 QQ 设置 →')) : null)
    }

    function PhoneAppsTab({ api, refreshTick }) {
      const [snapshot, setSnapshot] = useState(null)
      const [qqStatus, setQqStatus] = useState(null)
      const [biliStatus, setBiliStatus] = useState(null)
      const [trace, setTrace] = useState(null)
      const [busy, setBusy] = useState('')
      const [tip, setTip] = useState('')
      const [pacingTip, setPacingTip] = useState(null)
      const [hiddenPopupKey, setHiddenPopupKey] = useState('')
      const [chatDraft, setChatDraft] = useState('')
      const [searchDraft, setSearchDraft] = useState('')
      const [botPid, setBotPid] = useState('')
      const [adminPid, setAdminPid] = useState('')
      const [confirmInject, setConfirmInject] = useState(false)
      const [biliQr, setBiliQr] = useState(null)
      const [biliQrStatus, setBiliQrStatus] = useState(null)
      const [biliLoginDone, setBiliLoginDone] = useState(false)
      const biliUpdateTimer = useRef(null)
      const aliveRef = useRef(true)
      const snapshotRef = useRef(null)

      const loadSnapshot = useCallback(async () => {
        try {
          const data = await api('_phone/apps', { timeoutMs: 15000 })
          if (aliveRef.current) {
            snapshotRef.current = data
            setSnapshot(data)
          }
          return data
        } catch (error) {
          if (aliveRef.current && !snapshotRef.current) setTip(`模拟手机运行时未连接：${error?.message || error}`)
          return null
        }
      }, [api])

      const loadManagers = useCallback(async () => {
        const [q, b, t] = await Promise.allSettled([
          api('_phone/qq/status', { timeoutMs: 15000 }),
          api('_phone/bili/status', { timeoutMs: 15000 }),
          api('_phone/trace', { timeoutMs: 15000 }),
        ])
        if (!aliveRef.current) return
        if (q.status === 'fulfilled') setQqStatus(q.value)
        if (b.status === 'fulfilled') setBiliStatus(b.value)
        if (t.status === 'fulfilled') setTrace(t.value)
      }, [api])

      useEffect(() => {
        aliveRef.current = true
        void loadSnapshot()
        void loadManagers()
        const screenTimer = setInterval(() => { void loadSnapshot() }, 4500)
        const managerTimer = setInterval(() => { void loadManagers() }, 9000)
        return () => {
          aliveRef.current = false
          clearInterval(screenTimer)
          clearInterval(managerTimer)
          if (biliUpdateTimer.current) clearTimeout(biliUpdateTimer.current)
        }
      }, [loadSnapshot, loadManagers, refreshTick])

      useEffect(() => {
        if (!adminPid && qqStatus?.admin_pid_suggestion) setAdminPid(String(qqStatus.admin_pid_suggestion))
      }, [qqStatus?.admin_pid_suggestion, adminPid])

      const vm = isObj(snapshot?.view_model) ? snapshot.view_model : { view: 'home' }
      const activeApp = snapshot?.active || ''
      const statusBar = isObj(snapshot?.status_bar) ? snapshot.status_bar : {}
      const viewKind = String(vm.view || (activeApp ? '' : 'home'))

      useEffect(() => {
        setSearchDraft(String(vm.query || ''))
      }, [vm.query])

      const topPopup = asArray(snapshot?.popups)[0] || null
      const popupKey = topPopup ? String(topPopup.id || `${topPopup.title || ''}:${topPopup.created_at || ''}`) : ''
      useEffect(() => {
        if (!topPopup || topPopup.type === 'announcement' || topPopup.type === 'at_me') return undefined
        const timer = setTimeout(() => setHiddenPopupKey(popupKey), 3500)
        return () => clearTimeout(timer)
      }, [popupKey, topPopup?.type])

      const doAct = async (action, params = {}, actor = 'human') => {
        setBusy(action)
        setPacingTip(null)
        try {
          const data = await api('_phone/act', {
            method: 'POST',
            body: { action, params, actor },
            timeoutMs: 120000,
          })
          if (data && (data.ok === false || data.code === 'pacing_budget' || data.code === 'phone_not_held')) {
            const code = String(data.code || '')
            setPacingTip({ code, text: data.error || data.observation || (code === 'pacing_budget' ? '当前观看/操作预算不足，请稍后再推进' : '动作未执行') })
          } else {
            setTip(`${action} 已完成`)
          }
          await loadSnapshot()
          if (action.startsWith('bili.') || action.startsWith('qq.')) void loadManagers()
          return data
        } catch (error) {
          const code = String(error?.code || error?.data?.code || '')
          const message = String(error?.data?.error || error?.message || '手机运行时未连接')
          if (code === 'pacing_budget' || code === 'phone_not_held') setPacingTip({ code, text: message })
          else setTip(message)
          return { ok: false, code, error: message }
        } finally {
          setBusy('')
        }
      }

      const dismissPopup = (popup) => {
        setHiddenPopupKey(popupKey)
        if (popup?.id) void doAct('popup_dismiss', { id: popup.id })
      }

      const sendChat = async () => {
        const content = chatDraft.trim()
        if (!content || !vm.chat_key) return
        const result = await doAct('qq.send_message', {
          chat_key: vm.chat_key,
          kind: vm.kind === 'private' ? 'private' : 'group',
          content,
        })
        if (result?.ok !== false && aliveRef.current) setChatDraft('')
      }

      const renderBadges = (appId) => {
        const badge = snapshot?.badges?.[appId] || {}
        const unread = Number(badge.unread) || 0
        if (!unread && !badge.at_me) return null
        return h('span', { className: 'gp-appbadges' },
          unread > 0 ? h('span', { className: 'gp-reddot' }, unread > 99 ? '99+' : String(unread)) : null,
          Number(badge.at_me) > 0 ? h('span', { className: 'gp-atpill' }, '@') : null)
      }

      const renderHome = () => h('div', { style: { flex: 1, display: 'flex', flexDirection: 'column' } },
        h('div', { style: { textAlign: 'center', padding: '24px 12px 8px', fontSize: '44px', fontWeight: 300, letterSpacing: '0.02em' } }, statusBar.time || fmtClock(Date.now()).slice(0, 5)),
        h('div', { className: 'gp-muted', style: { textAlign: 'center' } }, '点击应用图标打开模拟 App'),
        h('div', { className: 'gp-appgrid' },
          [
            { id: 'qq', label: 'QQ', text: 'QQ' },
            { id: 'bilibili', label: 'B站', text: 'B站' },
            { id: 'browser', label: '浏览器', text: '搜索' },
          ].map((item) => h('button', { key: item.id, type: 'button', className: 'gp-appicon', onClick: () => { void doAct('open_app', { app: item.id }) } },
            h('div', { className: 'gp-appiconbox' }, item.text, renderBadges(item.id)),
            h('span', null, item.label)))),
        h('div', { className: 'gp-faint', style: { marginTop: 'auto', textAlign: 'center', padding: '14px 12px' } }, '屏幕每次最多显示 10–12 行 · 视频按时长推进 · 浏览器逐屏浏览'))

      const renderQq = () => {
        const isChat = viewKind === 'chat'
        const chats = asArray(vm.chats)
        const unreadTotal = chats.reduce((sum, item) => sum + (Number(item.unread) || 0), 0)
        const backAction = isChat ? () => doAct('qq.close_chat') : () => doAct('back')
        return h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0 } },
          h('div', { className: 'gp-phone-bar' },
            h('button', { type: 'button', className: 'sm ghost', onClick: backAction }, '‹ 返回'),
            h('strong', { className: 'gp-grow gp-clamp1' }, isChat ? (vm.name || '会话') : 'QQ 消息'),
            unreadTotal > 0 ? h('span', { className: 'gp-badge err' }, `${unreadTotal} 未读`) : null),
          isChat ? h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0 } },
            h('div', { className: 'gp-bubbles', style: { overflowY: 'auto', maxHeight: '360px' } },
              asArray(vm.messages).map((msg, index) => h('div', { key: `${index}-${msg.ts_str || ''}`, className: `gp-bubble-wrap${msg.self ? ' self' : ''}` },
                h('span', { className: 'gp-faint' }, `${msg.self ? '我' : (msg.sender || '对方')}${msg.ts_str ? ` · ${msg.ts_str}` : ''}`),
                h('div', { className: `gp-bubble${msg.self ? ' self' : ''}` }, msg.text || ''))),
              !asArray(vm.messages).length ? h('div', { className: 'gp-empty' }, '当前窗口暂无最近消息') : null),
            h('div', { style: { marginTop: 'auto', padding: '8px 10px', borderTop: '1px solid var(--dsw-alias-border-l2)', background: 'var(--dsw-alias-bg-layer-1)' } },
              h('div', { style: { display: 'flex', gap: '6px' } },
                h('input', { value: chatDraft, placeholder: '输入消息…', style: { flex: 1 }, onChange: (e) => setChatDraft(e.target.value), onKeyDown: (e) => { if (e.key === 'Enter') void sendChat() } }),
                h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy) || !chatDraft.trim(), onClick: sendChat }, '发送')),
              h('div', { className: 'gp-row between', style: { marginTop: '5px' } },
                h('span', { className: 'gp-faint' }, '经 Hub Outbox → OneBot 投递（手机未接入时留在 pending）'),
                h('button', { type: 'button', className: 'sm ghost', onClick: () => { void doAct('qq.open_chat', { chat_key: vm.chat_key }) } }, '标记已读'))))
            : h('div', { style: { flex: 1 } },
              chats.map((chat, index) => h('button', {
                key: chat.chat_key || index,
                type: 'button',
                className: 'gp-chatrow',
                onClick: () => { void doAct('qq.open_chat', { chat_key: chat.chat_key }) },
              },
              h('span', { className: 'gp-avatar' }, chat.avatar_text || String(chat.name || '聊').slice(0, 1)),
              h('div', { className: 'gp-col gp-grow', style: { gap: '3px' } },
                h('div', { className: 'gp-row between', style: { gap: '4px' } },
                  h('strong', { className: 'gp-clamp1' }, chat.name || '未命名会话'),
                  h('span', { className: 'gp-faint gp-nowrap' }, chat.time_str || '')),
                h('div', { className: 'gp-row between', style: { gap: '4px' } },
                  h('span', { className: 'gp-muted gp-clamp1' }, chat.last_preview || '（暂无消息预览）'),
                  h('span', { className: 'gp-row', style: { gap: '4px', flexWrap: 'nowrap' } },
                    chat.at_me ? h('span', { className: 'gp-atpill' }, '[有人@我]') : null,
                    chat.has_announcement ? h('span', { className: 'gp-badge' }, '📢') : null,
                    Number(chat.unread) > 0 ? h('span', { className: 'gp-reddot' }, Number(chat.unread) > 99 ? '99+' : String(chat.unread)) : null))))),
              !chats.length ? h('div', { className: 'gp-empty', style: { margin: '12px' } }, '暂无会话（可先点击「QQ」刷新或检查 OneBot 连接）') : null,
              h('div', { style: { padding: '10px' } }, h('button', { type: 'button', className: 'sm', onClick: () => { void doAct('qq.list_chats') } }, '刷新会话列表'))))
      }

      const renderBili = () => {
        const video = isObj(vm.video) ? vm.video : null
        const pos = Number(vm.position_sec) || 0
        const dur = Number(vm.duration_sec || video?.duration_sec) || 0
        const pct = dur > 0 ? Math.max(0, Math.min(100, (pos / dur) * 100)) : 0
        const imageUrl = vm.sheet_url || vm.cover_url
        const stateText = vm.finished ? '已看完' : vm.paused ? '暂停' : '播放中'
        return h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1 } },
          h('div', { className: 'gp-phone-bar' },
            h('button', { type: 'button', className: 'sm ghost', onClick: () => { void doAct('back') } }, '‹ 返回'),
            h('strong', { className: 'gp-grow' }, 'B站播放器'),
            h('button', { type: 'button', className: 'sm ghost', onClick: () => { void doAct('bili.feed_refresh') } }, '刷新推荐')),
          h('div', { className: 'gp-player' },
            imageUrl ? h('img', { src: phoneMediaUrl(imageUrl), alt: video?.title || '视频画面' }) : h('span', null, video ? '画面抽帧生成中…' : '尚未打开视频'),
            h('span', { className: 'gp-player-tag', style: { left: '7px' } }, 'B站'),
            h('span', { className: 'gp-player-tag', style: { right: '7px' } }, `${vm.speed || 1}x`),
            h('div', { className: 'gp-subtitle' }, vm.current_subtitle || '字幕将在推进播放后由维护层提取')),
          h('div', { className: 'gp-col', style: { padding: '10px 12px' } },
            h('strong', { className: 'gp-clamp2', title: video?.title || '' }, video?.title || '暂无正在播放的视频'),
            h('div', { className: 'gp-muted' }, video?.up_name ? `UP 主：${video.up_name}` : (vm.note || '点下方「刷下一个」或从推荐流打开视频')),
            h('div', { className: 'gp-mini-progress' }, h('span', { style: { width: `${pct}%` } })),
            h('div', { className: 'gp-row between' },
              h('span', { className: 'gp-faint' }, `${fmtMediaSeconds(pos)} / ${fmtMediaSeconds(dur)}`),
              h('span', { className: `gp-faint ${vm.finished ? 'gp-ok' : ''}` }, stateText)),
            h('div', { className: 'gp-chips' },
              h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => { void doAct('bili.feed_next') } }, '刷下一个'),
              h('button', { type: 'button', className: 'sm primary', disabled: Boolean(busy), onClick: () => { void doAct('bili.watch_step', { seconds: 10 }) } }, busy === 'bili.watch_step' ? '抽帧/字幕中…' : '观看 10 秒'),
              h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => { void doAct(vm.paused ? 'bili.resume' : 'bili.pause') } }, vm.paused ? '继续' : '暂停'),
              h('button', { type: 'button', className: 'sm', disabled: Boolean(busy) || Number(vm.speed) === 2, onClick: () => { void doAct('bili.set_speed', { speed: 2 }) } }, '设为 2x'))))
      }

      const renderBrowser = () => {
        const results = asArray(vm.results)
        const pageInfo = isObj(vm.page) ? vm.page : {}
        const runSearch = (query) => {
          const clean = String(query || '').trim()
          if (clean) void doAct('browser.search', { query: clean })
        }
        let body = null
        if (viewKind === 'results') {
          body = h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1 } },
            h('div', { className: 'gp-row between', style: { padding: '9px 11px', borderBottom: '1px solid var(--dsw-alias-border-l1)' } },
              h('strong', { className: 'gp-clamp1' }, `搜索「${vm.query || ''}」· 第 ${vm.page_batch ?? 1} 批`),
              h('span', { className: 'gp-faint' }, `${results.length} 条标题`)),
            h('div', { style: { flex: 1 } },
              results.map((item, i) => h('button', {
                key: `${item.rank || i + 1}-${item.title || ''}`,
                type: 'button',
                className: 'gp-search-item',
                onClick: () => { void doAct('browser.open_result', { index: i + 1 }) },
              },
              h('div', { className: 'gp-row', style: { flexWrap: 'nowrap', alignItems: 'flex-start' } },
                h('span', { className: 'gp-rank' }, String(i + 1)),
                h('div', { className: 'gp-col gp-grow', style: { gap: '3px' } },
                  h('strong', null, item.title || '未命名结果'),
                  h('span', { className: 'gp-faint gp-clamp1' }, item.domain || ''))))),
              !results.length ? h('div', { className: 'gp-empty', style: { margin: '10px' } }, '暂无搜索结果') : null),
            h('div', { style: { padding: '9px 11px', borderTop: '1px solid var(--dsw-alias-border-l2)', background: 'var(--dsw-alias-bg-layer-1)' } },
              h('button', { type: 'button', className: 'sm', style: { width: '100%' }, disabled: Boolean(busy) || vm.has_more_results === false, onClick: () => { void doAct('browser.scroll_results') } }, '往下滑（更多结果）')))
        } else if (viewKind === 'article') {
          const screenIndex = Number(pageInfo.screen_index ?? vm.screen_index) || 0
          const screenCount = Number(pageInfo.screen_count ?? vm.screen_count) || 1
          const hasMore = pageInfo.has_more ?? vm.has_more
          body = h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0 } },
            h('div', { className: 'gp-col', style: { padding: '10px 11px', borderBottom: '1px solid var(--dsw-alias-border-l1)', gap: '3px' } },
              h('strong', { className: 'gp-clamp2' }, pageInfo.title || vm.title || '网页正文'),
              h('div', { className: 'gp-faint gp-clamp1', title: pageInfo.url || vm.url || '' }, pageInfo.url || vm.url || '')),
            h('div', { className: 'gp-col', style: { padding: '10px 12px', flex: 1, gap: '7px' } },
              asArray(vm.lines).map((line, i) => h('div', { key: i, className: 'gp-preline', style: { fontSize: '12.5px' } }, line || ' ')),
              !asArray(vm.lines).length ? h('div', { className: 'gp-faint' }, '当前屏暂无可显示文本') : null),
            h('div', { className: 'gp-col', style: { padding: '9px 10px', borderTop: '1px solid var(--dsw-alias-border-l2)', background: 'var(--dsw-alias-bg-layer-1)', gap: '6px' } },
              h('div', { className: 'gp-row between' },
                h('span', { className: 'gp-faint' }, `第 ${screenIndex + 1} / ${screenCount} 屏`),
                h('button', { type: 'button', className: 'sm primary', disabled: Boolean(busy) || hasMore === false, onClick: () => { void doAct('browser.scroll_page') } }, '往下滑一屏')),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => { void doAct('browser.back_to_results') } }, '返回搜索结果')))
        } else {
          body = h('div', { className: 'gp-col', style: { padding: '22px 14px' } },
            h('h3', null, '模拟浏览器'),
            h('p', { className: 'gp-muted' }, '搜索先返回 10 条标题，点进结果后每屏只显示当前一屏内容；往下滑再读下一屏。'),
            h('div', { className: 'gp-chips' },
              ['量子计算', 'GitHub 热门项目', '厨房收纳技巧'].map((word) => h('button', { key: word, type: 'button', className: 'sm ghost', onClick: () => { setSearchDraft(word); runSearch(word) } }, word))))
        }
        return h('div', { style: { display: 'flex', flexDirection: 'column', flex: 1 } },
          h('form', {
            className: 'gp-phone-bar',
            onSubmit: (e) => { e.preventDefault(); runSearch(searchDraft) },
          },
          h('input', { value: searchDraft, placeholder: '输入关键词让 AI/你搜索', style: { flex: 1, fontSize: '12px' }, onChange: (e) => setSearchDraft(e.target.value) }),
          h('button', { type: 'submit', className: 'sm primary', disabled: Boolean(busy) || !searchDraft.trim() }, '搜索')),
          body)
      }

      const renderScreenBody = () => {
        if (activeApp === 'qq') return renderQq()
        if (activeApp === 'bilibili') return renderBili()
        if (activeApp === 'browser') return renderBrowser()
        return renderHome()
      }

      const badgeSummary = Object.entries(isObj(snapshot?.badges) ? snapshot.badges : {}).map(([key, item]) => `${key}: ${item?.unread || 0} 未读${item?.at_me ? ` / @我 ${item.at_me}` : ''}`).join('；') || '暂无角标数据'
      const limits = snapshot?.limits
      const limitsText = isObj(limits)
        ? Object.entries(limits).map(([key, value]) => `${key}=${typeof value === 'object' ? JSON.stringify(value) : value}`).join('；')
        : (Array.isArray(limits) ? limits.join('；') : (limits ? String(limits) : '每次最多 10–12 行；正文每次只给当前一屏；视频按真实时长预算推进，不可秒看完'))
      const traceItems = Array.isArray(trace) ? trace : (Array.isArray(trace?.items) ? trace.items : (Array.isArray(trace?.runs) ? trace.runs : []))
      const nativeFacts = qqStatus?.native_facts
      const nativeText = Array.isArray(nativeFacts)
        ? nativeFacts.join('；')
        : (nativeFacts && typeof nativeFacts === 'object' ? JSON.stringify(nativeFacts) : (nativeFacts || 'Node 桥本身无头后台运行；Windows 官方 QQ 需图形窗口扫码（原生 login-qr 仅限 Linux/X11）；使用 -AdminPid 排除你的个人 QQ，避免注入主号（建议专用机器人小号）。'))
      const qqProcs = asArray(qqStatus?.qq_processes)
      const readiness = qqStatus?.readiness || {}
      const onebot = qqStatus?.onebot_http || {}
      const yt = biliStatus?.tools?.yt_dlp || {}
      const biliLogin = biliStatus?.login || {}
      const biliUpdate = biliStatus?.update_state || {}
      const biliProgress = Math.max(0, Math.min(100, Number(biliUpdate.progress) || 0))

      const pidNumberOrText = (value) => {
        const text = String(value || '').trim()
        if (!text) return undefined
        const n = Number(text)
        return Number.isInteger(n) && n > 0 ? n : text
      }

      const startConfiguredBridge = () => {
        const chosenBot = pidNumberOrText(botPid)
        const chosenAdmin = pidNumberOrText(adminPid) || qqStatus?.admin_pid_suggestion
        const payload = chosenBot && confirmInject
          ? { bot_pid: chosenBot, ...(chosenAdmin ? { admin_pid: chosenAdmin } : {}), confirm_inject: true }
          : { ...(chosenAdmin ? { admin_pid: chosenAdmin } : {}), confirm_inject: false }
        void (async () => {
          setBusy('qq-neronet-start')
          try {
            const result = await api('_phone/qq/neronet/start', { method: 'POST', body: payload, timeoutMs: 120000 })
            setTip(result?.ok === false
              ? (result?.error || '桥启动失败')
              : (payload.confirm_inject ? `已按确认配置向 BotPid=${payload.bot_pid} 启动/重启桥` : '已启动后台待机桥（未注入个人 QQ）'))
            await loadManagers()
          } catch (error) {
            setTip(error?.message || '桥启动失败')
          } finally {
            setBusy('')
          }
        })()
      }

      const simpleQqPost = (path, label) => {
        void (async () => {
          setBusy(path)
          try {
            const data = await api(`_phone/${path}`, { method: 'POST', body: {}, timeoutMs: 120000 })
            setTip(data?.ok === false ? (data?.error || `${label}失败`) : (data?.message || data?.observation || `${label}已提交`))
            await loadManagers()
          } catch (error) {
            setTip(error?.message || `${label}失败`)
          } finally {
            setBusy('')
          }
        })()
      }

      const getBiliQr = async () => {
        setBusy('bili-qr')
        try {
          const data = await api('_phone/bili/qr', { timeoutMs: 30000 })
          setBiliQr(data)
          setBiliQrStatus(null)
          setBiliLoginDone(false)
        } catch (error) {
          setTip(error?.message || 'B站二维码获取失败')
        } finally {
          setBusy('')
        }
      }

      useEffect(() => {
        if (!biliQr?.qrcode_key || biliLoginDone) return undefined
        let stopped = false
        const check = async () => {
          try {
            const data = await api('_phone/bili/qr/status', { timeoutMs: 15000 })
            if (stopped) return
            setBiliQrStatus(data)
            if (data?.logged_in) {
              setBiliLoginDone(true)
              setTip(`B站扫码登录成功${data.mid_masked ? `（${data.mid_masked}）` : ''}`)
              void loadManagers()
            }
          } catch { /* keep polling quietly */ }
        }
        const timer = setInterval(() => { void check() }, 2000)
        return () => { stopped = true; clearInterval(timer) }
      }, [api, biliQr?.qrcode_key, biliLoginDone, loadManagers])

      const updateBiliTools = async () => {
        setBusy('bili-update')
        try {
          await api('_phone/bili/update', { method: 'POST', body: {}, timeoutMs: 120000 })
          let rounds = 0
          const poll = async () => {
            try {
              const status = await api('_phone/bili/status', { timeoutMs: 15000 })
              if (!aliveRef.current) return
              setBiliStatus(status)
              const us = status?.update_state || {}
              if (neroProgressActive(us) && rounds < 90) {
                rounds += 1
                biliUpdateTimer.current = setTimeout(() => { void poll() }, 2000)
              } else {
                setTip(us.message || '刷视频工具更新流程已结束')
                setBusy('')
              }
            } catch {
              if (aliveRef.current) setBusy('')
            }
          }
          await poll()
        } catch (error) {
          setTip(error?.message || 'B站工具更新失败')
          setBusy('')
        }
      }

      const renderPopup = () => {
        if (!topPopup || (hiddenPopupKey && hiddenPopupKey === popupKey)) return null
        if (topPopup.type === 'announcement') {
          return h('div', { className: 'gp-popup', role: 'dialog', 'aria-label': '群公告' },
            h('strong', null, '📢 群公告'),
            h('div', { className: 'gp-preline' }, topPopup.body || topPopup.title || ''),
            h('button', { type: 'button', className: 'primary sm', onClick: () => dismissPopup(topPopup) }, '知道了'))
        }
        return h('div', { className: 'gp-popup', style: topPopup.type === 'at_me' ? { borderColor: 'var(--dsw-alias-state-error-primary)' } : undefined },
          h('div', { className: 'gp-row between' },
            h('span', { className: topPopup.type === 'at_me' ? 'gp-atpill' : 'gp-badge info' }, topPopup.type === 'at_me' ? '@我' : '新消息'),
            h('button', { type: 'button', className: 'sm ghost', onClick: () => dismissPopup(topPopup) }, '×')),
          h('strong', null, topPopup.title || (topPopup.type === 'at_me' ? '有人@我' : '通知')),
          topPopup.body ? h('div', { className: 'gp-muted gp-preline' }, topPopup.body) : null)
      }

      return h('div', { className: 'gp-tab' },
        tip ? h('div', { className: 'gp-banner info' }, h('span', { className: 'gp-grow' }, tip), h('button', { type: 'button', className: 'sm ghost', onClick: () => setTip('') }, '关闭')) : null,
        h('div', { className: 'gp-phone-layout' },
          h('div', { className: 'gp-phone-col' },
            h('div', { className: 'gp-phone-shell' },
              h('div', { className: 'gp-phone-notch' }),
              h('div', { className: 'gp-phone-status' },
                h('span', null, statusBar.time || '--:--'),
                h('span', { className: 'gp-row', style: { gap: '8px', flexWrap: 'nowrap' } },
                  h('span', { title: '信号' }, '▂▄▆'),
                  h('span', null, statusBar.wifi === false ? 'WiFi×' : 'WiFi'),
                  h('span', null, `🔋${statusBar.battery ?? '—'}%`))),
              h('div', { className: 'gp-phone-screen' },
                renderPopup(),
                renderScreenBody()),
              h('button', { type: 'button', className: 'gp-phone-homebar', title: '回到主屏 Home', style: { display: 'block', padding: 0, border: 0, cursor: 'pointer', minHeight: '4px', height: '4px' }, onClick: () => { void doAct('home') } })),
            h('div', { className: 'gp-row', style: { justifyContent: 'center' } },
              h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => { void doAct('home') } }, 'Home 主屏'),
              h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => { void doAct('back') } }, '系统返回'),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => { void loadSnapshot(); void loadManagers() } }, '刷新快照')),
            pacingTip ? h('div', { className: 'gp-banner warn', style: { background: 'rgba(230,170,40,0.14)', borderColor: 'var(--dsw-alias-state-warning-primary)' } },
              h('span', { className: 'gp-grow' }, `${pacingTip.code === 'pacing_budget' ? '观看/操作时间预算提示' : pacingTip.code === 'phone_not_held' ? '手机门控提示' : '模拟手机提示'}：${pacingTip.text}`),
              h('button', { type: 'button', className: 'sm ghost', onClick: () => setPacingTip(null) }, '知道了')) : null),

          h('div', { className: 'gp-phone-col' },
            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-cardhead' },
                h('div', { className: 'gp-cardtitle' }, '手机兼容层与限制规则'),
                h('span', { className: 'gp-badge' }, `active: ${activeApp || 'home'}`)),
              h('div', { className: 'gp-muted' }, `屏幕规则：${limitsText}`),
              h('div', { className: 'gp-faint' }, `角标汇总：${badgeSummary}`),
              h('div', { className: 'gp-grid' },
                asArray(snapshot?.apps).map((app) => h('div', { key: app.id, className: 'gp-item' },
                  h('div', { className: 'gp-itemhead' },
                    h('strong', { className: 'gp-grow' }, app.name || app.id),
                    h('span', { className: 'gp-badge' }, `v${app.version || '—'}`),
                    app.updatable ? h('span', { className: 'gp-badge info' }, app.update_kind || '可更新') : null),
                  h('div', { className: 'gp-chips' }, asArray(app.capabilities).map((cap) => h('span', { key: cap, className: 'gp-chip static' }, cap))))),
                !asArray(snapshot?.apps).length ? h('div', { className: 'gp-muted' }, '连接 Phone Runtime 后显示已注册的 QQ / B站 / 浏览器兼容层信息。') : null),
              h('h3', null, '维护层执行审计（最近 8 条）'),
              h('div', { className: 'gp-col' },
                traceItems.slice(0, 8).map((item, index) => h('div', { key: item.id || index, className: 'gp-row', style: { fontSize: '11.5px', justifyContent: 'space-between' } },
                  h('span', { className: 'gp-mono gp-grow' }, `${item.tool || item.action || item.intent || '?'} · actor=${item.actor || '—'}`),
                  h('span', { className: item.ok === false ? 'gp-err' : 'gp-ok' }, item.ok === false ? '失败' : 'ok'),
                  h('span', { className: 'gp-faint' }, item.elapsed_ms !== undefined ? `${item.elapsed_ms}ms` : (item.duration_ms !== undefined ? `${item.duration_ms}ms` : (item.time || item.created_at || ''))))),
                !traceItems.length ? h('div', { className: 'gp-faint' }, '暂无维护层工具调用记录') : null)),

            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-cardhead' },
                h('div', { className: 'gp-cardtitle' }, 'QQ 详细管理（NeroNet / OneBot）'),
                h('span', { className: `gp-badge ${qqStatus?.bridge_running ? 'ok' : ''}` }, qqStatus?.bridge_running ? '桥运行中' : '桥未运行')),
              h('div', { className: 'gp-muted' }, `原生模式：${nativeText}`),
              h('div', { className: 'gp-col' },
                h('div', { className: 'gp-fieldlabel' }, '检测到的官方 QQ 进程（点击选中 BotPid）'),
                qqProcs.map((proc) => h('button', { key: proc.pid, type: 'button', className: `sm ghost${String(botPid) === String(proc.pid) ? ' primary' : ''}`, style: { justifyContent: 'flex-start', textAlign: 'left' }, onClick: () => setBotPid(String(proc.pid)) },
                  `PID ${proc.pid} (${proc.w || '?'}×${proc.h || '?'}) · ${proc.main_window_title || '无窗口标题'} · ${shortText(proc.path || '', 48)}`)),
                !qqProcs.length ? h('div', { className: 'gp-faint' }, '未检测到官方 QQ 进程；可先点上方「打开 QQ 登录窗」或纯后台待机。') : null),
              h('div', { className: 'gp-formrow' },
                h(Field, { label: 'bot_pid（留空=只后台待机，不注入）', grow: true }, h('input', { value: botPid, placeholder: '专用机器人小号 PID', onChange: (e) => setBotPid(e.target.value) })),
                h(Field, { label: 'admin_pid（排除的个人 QQ）', grow: true }, h('input', { value: adminPid, placeholder: String(qqStatus?.admin_pid_suggestion || ''), onChange: (e) => setAdminPid(e.target.value) }))),
              h('label', { className: 'gp-check' },
                h('input', { type: 'checkbox', checked: confirmInject, onChange: (e) => setConfirmInject(e.target.checked) }),
                h('span', null, '我确认允许 NeroNet 向所选 BotPid 注入组件（仅限专用小号）')),
              h('div', { className: 'gp-chips' },
                h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy), onClick: startConfiguredBridge }, '启动/重启桥'),
                h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => simpleQqPost('qq/neronet/stop', '停止桥') }, '停止桥'),
                h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: () => simpleQqPost('qq/neronet/configure', 'OneBot 配置写入') }, '写入/重载 OneBot 配置')),
              botPid.trim() && !confirmInject ? h('div', { className: 'gp-faint gp-warn' }, '已填写 bot_pid 但未勾选注入确认：启动时将仅后台待机（confirm_inject=false）。') : null,
              h('div', { className: 'gp-kv' },
                h('dt', null, '安装 / 版本'), h('dd', null, `${qqStatus?.installed ? '已安装' : '未安装'} · ${qqStatus?.installed_version || '—'}（最新 ${qqStatus?.latest_version || '—'}）`),
                h('dt', null, 'readiness'), h('dd', null, `${readiness.state || '—'} · ready=${Boolean(readiness.ready)} · waitingForLogin=${Boolean(readiness.waitingForLogin)} · ${readiness.reason || '—'}`),
                h('dt', null, 'OneBot HTTP'), h('dd', null, `reachable=${Boolean(onebot.reachable)} · online=${Boolean(onebot.online)} · self_id=${onebot.self_id || '—'}`),
                h('dt', null, 'OneBot WebUI'), h('dd', { className: 'gp-mono' }, qqStatus?.webui_port ? `http://127.0.0.1:${qqStatus.webui_port}（请在浏览器新标签打开）` : '—'))),

            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-cardtitle' }, 'B站管理'),
              h('div', { className: 'gp-row between' },
                h('div', { className: 'gp-muted' }, biliLogin.logged_in ? `已登录：${biliLogin.mid_masked || 'B站账号'}` : '未登录 B站（搜索/公开视频可用，扫码可解锁个人功能）'),
                h('div', { className: 'gp-chips' },
                  h('button', { type: 'button', className: 'sm', disabled: Boolean(busy), onClick: getBiliQr }, '获取B站登录二维码'),
                  biliLogin.logged_in ? h('button', { type: 'button', className: 'sm danger', onClick: () => { void (async () => { await api('_phone/bili/logout', { method: 'POST', body: {} }); await loadManagers() }).catch((e) => setTip(e?.message || '退出失败')) } }, '退出登录') : null)),
              biliQr?.qr_image_data_url ? h('div', { className: 'gp-row' },
                h('img', { src: biliQr.qr_image_data_url, alt: 'B站登录二维码', style: { width: '160px', height: '160px', objectFit: 'contain', borderRadius: '8px', border: '1px solid var(--dsw-alias-border-l2)' } }),
                h('div', { className: 'gp-col' },
                  h('span', { className: biliLoginDone ? 'gp-ok' : 'gp-muted' }, biliLoginDone ? '✓ 已扫码登录成功' : (biliQrStatus?.status_text || '请用 B站 App 扫码（每 2 秒自动检查）')),
                  h('span', { className: 'gp-faint gp-mono' }, biliQr.qrcode_key ? `key: ${shortText(biliQr.qrcode_key, 20)}` : ''))) : null,
              h('div', { className: 'gp-row between' },
                h('span', { className: 'gp-muted' }, `yt-dlp：${yt.version || '未安装'} / 最新 ${yt.latest_version || '—'} · Whisper：${valueText(biliStatus?.tools?.whisper_model, 40)}`),
                h('button', { type: 'button', className: 'primary sm', disabled: Boolean(busy), onClick: updateBiliTools }, busy === 'bili-update' ? '下载/更新中…' : '一键下载/更新刷视频工具')),
              neroProgressActive(biliUpdate) || busy === 'bili-update' ? h('div', { className: 'gp-col', style: { gap: '4px' } },
                h('div', { className: 'gp-mini-progress' }, h('span', { style: { width: `${biliProgress}%` } })),
                h('span', { className: 'gp-faint' }, `${biliUpdate.message || biliProgress + '%'}${asArray(biliUpdate.log_tail).length ? ` · ${asArray(biliUpdate.log_tail).slice(-1)[0]}` : ''}`)) : null,
              h('div', { className: 'gp-faint' }, 'B站数据接口无需下载本体，视频流/抽帧工具与 yt-dlp 支持在线自更新。')),

            h('section', { className: 'gp-card' },
              h('div', { className: 'gp-cardtitle' }, 'AI 使用提示'),
              h('p', { className: 'gp-muted' }, '主 AI 无工具，只输出想/做/speech；维护层 AI（Planner 行动翻译）根据 doing 意图翻译并执行工具调用（原 galaxy_phone_act / galaxy_phone_status 适配路径由维护层调用，不可用时规则降级）。外部真实消息与手机画面仍受 Hub 手机门控：手机不在手上时会被拒绝（phone_not_held），维护层需先执行 take_phone / take phone 拿到手机。'),
              h('p', { className: 'gp-muted' }, '你在本页操作左侧模拟器时使用 actor=human，只是人类在改变模拟器屏幕，不会替 AI 绕过门控：维护层经 /ai/screen 与 Phone Runtime 依然检查 Hub 的 held 状态。')))))
    }

    // -----------------------------------------------------------------------
    // Page
    // -----------------------------------------------------------------------

    function Page() {
      const [tab, setTab] = useState('overview')
      const [threadId, setThreadId] = useState(null)
      const [refreshTick, setRefreshTick] = useState(0)
      const [apiKey, setApiKeyState] = useState(readStoredKey)
      const [mode, setMode] = useState('proxy')
      const [eventFilters, setEventFilters] = useState({ ...DEFAULT_EVENT_FILTERS })
      const [selectedEventId, setSelectedEventId] = useState(null)
      const modeRef = useRef('proxy')
      const keyRef = useRef(apiKey)

      const apiRequest = useCallback(async (route, options) => {
        const result = await requestGalaxy(route, options || {}, { mode: modeRef.current, apiKey: keyRef.current })
        if (result.mode !== modeRef.current) {
          modeRef.current = result.mode
          setMode(result.mode)
        }
        return result.data
      }, [])

      const healthPoll = usePolling(() => apiRequest('health', { timeoutMs: 7000 }), [refreshTick])
      const health = isObj(healthPoll.data) ? healthPoll.data : null
      const online = Boolean(health && health.ok !== false) && !healthPoll.error
      const checking = healthPoll.loading && !healthPoll.data
      const connError = healthPoll.error || ''
      const backendUrl = health && health.backend_url ? health.backend_url : DIRECT_BASE

      const saveKey = useCallback((value) => {
        keyRef.current = value
        setApiKeyState(value)
        writeStoredKey(value)
      }, [])

      const refreshAll = useCallback((reloadHealth) => {
        setRefreshTick((value) => value + 1)
        if (reloadHealth !== false) healthPoll.reload()
      }, [healthPoll.reload])

      const navigate = useCallback((nextTab) => {
        setTab(nextTab)
      }, [])

      const openThread = useCallback((id) => {
        setThreadId(id || null)
        setTab('chat')
      }, [])

      const openEvent = useCallback((id) => {
        setEventFilters({ ...DEFAULT_EVENT_FILTERS })
        setSelectedEventId(id || null)
        setTab('events')
      }, [])

      const openCue = useCallback((cue) => {
        const name = String(cue || '').trim()
        setEventFilters({ ...DEFAULT_EVENT_FILTERS, q: name })
        setSelectedEventId(null)
        setTab('events')
      }, [])

      const applyEventFilters = useCallback((next) => {
        setEventFilters({ ...DEFAULT_EVENT_FILTERS, ...(next || {}) })
      }, [])

      const activeTab = TABS.find((item) => item.id === tab) || TABS[0]
      const statusClass = checking ? 'is-checking' : online ? 'is-online' : 'is-offline'
      const statusLabel = checking ? '连接中…' : online ? `后端在线${health && health.version ? ` v${health.version}` : ''}` : '后端离线'
      const lastSync = healthPoll.syncedAt ? fmtClock(healthPoll.syncedAt) : '—'

      const tabProps = {
        api: apiRequest,
        online,
        mode,
        refreshTick,
        health,
        threadId,
        setThreadId,
        navigate,
        openThread,
        openEvent,
        openCue,
        apiKey,
        onSaveKey: saveKey,
        reloadAll: refreshAll,
      }

      const [navQuery, setNavQuery] = useState('')
      const mainModelPoll = usePolling(() => apiRequest('model-assignments', { timeoutMs: 7000 }).catch(() => null), [refreshTick])
      const mainInfo = mainModelPoll.data && mainModelPoll.data.assignments && mainModelPoll.data.assignments.main ? mainModelPoll.data.assignments.main : null
      const mainModelLabel = mainInfo && mainInfo.mode === 'model' && mainInfo.model ? `${mainInfo.provider || ''}/${mainInfo.model}` : `默认（${health && health.upstream && health.upstream.model ? health.upstream.model : '自动'}）`

      const groups = ['概览', '维护层', '记忆与线索', '人格与对话', '运行与审计']
      const nq = navQuery.trim().toLowerCase()
      const visibleTabs = TABS.filter((item) => !nq || `${item.label} ${item.desc || ''}`.toLowerCase().includes(nq))

      return h('div', { className: 'galaxy-person', role: 'region', 'aria-label': 'Galaxy 人格中枢' },
        h('style', null, CSS),
        h('header', { className: 'gp-top' },
          h('div', { className: 'gp-top-main' },
            h('h1', null, activeTab.label === '总览' ? 'Galaxy 人格中枢' : `Galaxy · ${activeTab.label}`),
            h('div', { className: 'gp-top-sub' }, activeTab.label === '总览' ? 'Galaxy Person Hub · 人格、记忆与维护层工作台' : activeTab.desc)),
          h('div', { className: 'gp-topmeta' },
            h('button', { type: 'button', className: 'gp-pill', title: '点击前往模型与 Agent 分配', onClick: () => setTab('models') },
              `主模型：${shortText(mainModelLabel, 30)}`),
            h('span', { className: `gp-pill ${statusClass}`, title: connError || (online ? '后端 /health 正常' : '后端不可达') },
              h('span', { className: 'gp-dot' }), statusLabel),
            mode === 'proxy' ? h('span', { className: 'gp-badge' }, 'DSH Host 通道') : h('span', { className: 'gp-badge info' }, '直连通道'),
            h('button', { type: 'button', className: online ? '' : 'primary', onClick: () => refreshAll(true) }, '刷新'))),
        h('div', { className: 'gp-shell' },
          h('nav', { className: 'gp-nav', 'aria-label': 'Galaxy 面板导航' },
            h('div', { className: 'gp-navsearch' },
              h('input', { value: navQuery, placeholder: '搜索功能…', onChange: (e) => setNavQuery(e.target.value), 'aria-label': '搜索面板功能' })),
            h(QQSidebarCard, { api: apiRequest, onOpenPhoneApps: () => setTab('phoneapps') }),
            groups.map((g) => {
              const items = visibleTabs.filter((item) => item.group === g)
              if (!items.length) return null
              return h('div', { key: g },
                h('div', { className: 'gp-navgroup' }, g),
                items.map((item) => h('button', {
                  key: item.id, type: 'button', className: `gp-navbtn${tab === item.id ? ' active' : ''}`,
                  title: item.desc || item.label,
                  'aria-current': tab === item.id ? 'page' : undefined,
                  onClick: () => setTab(item.id),
                }, h(Glyph, { id: item.id }), h('span', null, item.label))))
            }),
            h('div', { className: 'gp-navfoot' },
              h('span', null, online ? '● 中枢已连接' : checking ? '◌ 正在连接…' : '○ 中枢离线'),
              h('span', null, mode === 'proxy' ? '经 DSH Host 代理' : '直连回退'),
              h('span', null, `状态同步 ${lastSync}`))),
          h('main', { className: 'gp-main' },
            !online && !checking ? h('div', { className: 'gp-banner err', role: 'status' },
              h('span', { className: 'gp-grow' }, `后端离线${connError ? `：${connError}` : ''}。插件找到可执行文件时会自动启动，面板每 ${Math.round(POLL_MS / 1000)} 秒重试。`),
              h('button', { type: 'button', className: 'primary sm', onClick: () => refreshAll(true) }, '重试连接')) : null,
            tab === 'overview' ? h(OverviewTab, tabProps) : null,
            tab === 'phoneapps' ? h(PhoneAppsTab, tabProps) : null,
            tab === 'maint' ? h(MaintenanceTab, tabProps) : null,
            tab === 'models' ? h(ModelSettingsTab, tabProps) : null,
            tab === 'knowledge' ? h(KnowledgeTab, tabProps) : null,
            tab === 'selfcore' ? h(SelfCoreTab, { ...tabProps, refreshTick }) : null,
            tab === 'chat' ? h(ChatTab, { ...tabProps, refreshTick }) : null,
            tab === 'persona' ? h(PersonaTab, { ...tabProps, refreshTick }) : null,
            tab === 'events' ? h(EventsTab, { ...tabProps, filters: eventFilters, onApplyFilters: applyEventFilters, selectedEventId, onSelectEvent: setSelectedEventId, openCue }) : null,
            tab === 'cues' ? h(CuesTab, { ...tabProps, openCue, openThread }) : null,
            tab === 'world' ? h(WorldTab, { ...tabProps, refreshTick }) : null,
            tab === 'actions' ? h(ActionsTab, { ...tabProps, refreshTick }) : null,
            tab === 'memory' ? h(MemoryTab, { ...tabProps, refreshTick }) : null,
            tab === 'outbox' ? h(OutboxTab, { ...tabProps, refreshTick }) : null,
            tab === 'worker' ? h(WorkerTab, { ...tabProps, refreshTick }) : null)))
    }

    function Icon() {
      return h('svg', {
        viewBox: '0 0 18 18', width: 18, height: 18, fill: 'none', 'aria-hidden': true,
      },
      h('path', { d: 'M9 9 4.6 4.2M9 9l4.4-4.8M9 9v5.2', stroke: 'currentColor', strokeWidth: 1.3, strokeLinecap: 'round', opacity: 0.65 }),
      h('circle', { cx: 3.9, cy: 3.5, r: 1.2, fill: 'currentColor' }),
      h('circle', { cx: 14.1, cy: 3.5, r: 1.2, fill: 'currentColor' }),
      h('circle', { cx: 9, cy: 15.1, r: 1.2, fill: 'currentColor' }),
      h('circle', { cx: 9, cy: 9, r: 4.5, fill: 'currentColor' }),
      h('circle', { cx: 9, cy: 7.7, r: 1.25, fill: 'var(--dsw-alias-bg-base)' }),
      h('path', { d: 'M6.7 11.6c.3-1.2 1.1-1.9 2.3-1.9s2 .7 2.3 1.9', stroke: 'var(--dsw-alias-bg-base)', strokeWidth: 1.1, strokeLinecap: 'round' }))
    }

    return {
      inject: ['slots'],
      apply(ctx) {
        ctx.slots.inject('sidebar.panellist', () => ctx.slots.register({
          name: 'sidebar.panellist',
          id: 'galaxy-person',
          order: 12,
          label: () => PANEL_LABEL,
        }, Icon))
        ctx.slots.inject('main', () => ctx.slots.register({
          name: 'main',
          key: 'galaxy-person',
        }, Page))
      },
    }
  },
})
