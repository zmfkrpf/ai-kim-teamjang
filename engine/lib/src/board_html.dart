/// Claude 대화창 안에 뜨는 김팀장 회의 보드 (MCP Apps View).
/// 외부 파일·스크립트 없이 한 파일로 동작한다. 엔진 토큰은 담지 않고, 모든 통신은 호스트를 거친 MCP 도구 호출로 한다.
const boardUri = 'ui://ai-kim-teamjang/board';
const boardMime = 'text/html;profile=mcp-app';

const boardHtml = r'''<!doctype html>
<html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root{--bg:#fff;--fg:#1f2328;--muted:#656d76;--line:#d8dee4;--chip:#eef2f7;--accent:#24324F;--warn:#9a6700;--ok:#1a7f37}
@media (prefers-color-scheme:dark){:root{--bg:#1e1e1e;--fg:#e6e6e6;--muted:#9da5ae;--line:#3a3f45;--chip:#2b3036;--accent:#8fb3ff;--warn:#d29922;--ok:#3fb950}}
*{box-sizing:border-box}body{margin:0;font:14px/1.55 system-ui,-apple-system,"Segoe UI","Malgun Gothic",sans-serif;background:var(--bg);color:var(--fg)}
.wrap{padding:14px 16px}
h1{font-size:15px;margin:0 0 4px}.sub{color:var(--muted);font-size:12px}
.row{display:flex;gap:8px;flex-wrap:wrap;margin:10px 0}
.chip{background:var(--chip);border-radius:999px;padding:3px 10px;font-size:12px}
.chip.now{outline:2px solid var(--accent);font-weight:600}.chip.paused{color:var(--warn)}
.status{font-weight:600}.status.done{color:var(--ok)}.status.warn{color:var(--warn)}
ol{list-style:none;padding:0;margin:8px 0;border-top:1px solid var(--line)}
li{padding:8px 0;border-bottom:1px solid var(--line)}
.who{font-weight:600;font-size:12.5px}.who .r{color:var(--muted);font-weight:400;margin-left:6px}
li.notice .who,li.notice .txt{color:var(--muted);font-size:12.5px}
li.interjection .who{color:var(--accent)}li.conclusion{background:var(--chip);padding:8px 10px;border-radius:8px}
.txt{white-space:pre-wrap;margin-top:2px}
.txt.clip{max-height:7.5em;overflow:hidden}
button{font:inherit}
.more{background:none;border:0;color:var(--accent);padding:0;cursor:pointer;font-size:12px}
form{display:flex;gap:8px;margin-top:10px}
input{flex:1;font:inherit;padding:8px 10px;border:1px solid var(--line);border-radius:8px;background:var(--bg);color:var(--fg)}
form button{border:0;border-radius:8px;padding:8px 14px;background:var(--accent);color:var(--bg);font-weight:600;cursor:pointer}
.hint{font-size:12px;color:var(--muted);margin-top:4px}
</style></head><body><div class="wrap">
<h1 id="agenda">김팀장 회의</h1><div class="sub" id="meta">불러오는 중…</div>
<div class="row" id="members"></div>
<div><span class="status" id="status"></span></div>
<ol id="log"></ol>
<form id="f"><input id="say" placeholder="팀장님 지시 (예: 단가 기준으로 다시 봐)" autocomplete="off"><button>보내기</button></form>
<div class="hint" id="hint">지시는 다음 발언 전에 모든 팀원에게 반영돼요.</div>
</div>
<script>
let seq=0;const pend={};let meetingId=null;let timer=null;let last=null;
const post=m=>window.parent.postMessage(m,'*');
const req=(method,params)=>new Promise(r=>{const id=++seq;pend[id]=r;post({jsonrpc:'2.0',id,method,params});});
function fail(msg){document.getElementById('meta').textContent=msg;document.getElementById('f').style.display='none';}
const note=(method,params)=>post({jsonrpc:'2.0',method,params:params||{}});
const esc=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const label={running:'발언 진행 중',waitingHost:'Claude 차례',paused:'모두 한도 도달 · 멈춤',needsAttention:'확인 필요',done:'회의 완료',draft:'준비 중'};
function render(v){
  if(!v||!v.id)return;last=v;meetingId=v.id;
  document.getElementById('agenda').textContent=v.agenda;
  document.getElementById('meta').textContent=`${v.round}/${v.rounds}라운드 · 회의 ID ${v.id} · 김팀장 앱에서도 같은 회의를 볼 수 있어요`;
  const cur=v.current||{};const nowId=(v.status==='done')?null:cur.memberId;
  document.getElementById('members').innerHTML=(v.members||[]).map(m=>`<span class="chip ${m.id===nowId?'now':''} ${m.paused?'paused':''}">${esc(m.name)}${m.id===nowId?' · 발언 중':''}${m.paused?(m.resetAt?' · 한도(초기화 '+esc(new Date(m.resetAt).toLocaleString())+')':' · 한도(초기화 시각 미확인)'):''}</span>`).join('')+(v.next?`<span class="chip">다음: ${esc(v.next)}</span>`:'');
  const st=document.getElementById('status');st.textContent=label[v.status]||v.status;st.className='status '+(v.status==='done'?'done':(v.status==='paused'||v.status==='needsAttention')?'warn':'');
  const who=e=>({interjection:'팀장님',notice:'알림',agenda:'안건',draftConclusion:(e.memberName||'')+' · 결론 초안',conclusion:(e.memberName||'')+' · 결론'})[e.kind]||e.memberName||'';
  document.getElementById('log').innerHTML=(v.entries||[]).filter(e=>e.kind!=='agenda').map((e,i)=>`<li class="${e.kind}"><div class="who">${esc(who(e))}<span class="r">${e.round}라운드</span></div><div class="txt ${e.text.length>400&&e.kind!=='conclusion'?'clip':''}" id="t${i}">${esc(e.text)}</div>${e.text.length>400&&e.kind!=='conclusion'?`<button class="more" data-i="${i}">더 보기</button>`:''}</li>`).join('');
  if(v.pendingInterjections&&v.pendingInterjections.length){document.getElementById('hint').textContent='대기 중인 지시 '+v.pendingInterjections.length+'건 · 다음 발언 전에 반영돼요.';}
  else document.getElementById('hint').textContent='지시는 다음 발언 전에 모든 팀원에게 반영돼요.';
  if(v.status==='done'&&timer){clearInterval(timer);timer=null;}
}
document.addEventListener('click',e=>{const b=e.target.closest('.more');if(!b)return;document.getElementById('t'+b.dataset.i).classList.remove('clip');b.remove();});
function fromResult(r){if(r&&r.structuredContent&&r.structuredContent.board)render(r.structuredContent.board);}
async function refresh(){if(!meetingId)return;const r=await req('tools/call',{name:'board_data',arguments:{meeting_id:meetingId}});if(r.__error){fail('보드 갱신 실패. 회의 ID '+meetingId+' · kimteam.exe watch '+meetingId+' 로 이어 보세요.');if(timer){clearInterval(timer);timer=null;}return;}fromResult(r);}
document.getElementById('f').addEventListener('submit',async e=>{e.preventDefault();const i=document.getElementById('say');const t=i.value.trim();if(!t||!meetingId)return;i.value='';const r=await req('tools/call',{name:'add_instruction',arguments:{meeting_id:meetingId,text:t}});fromResult(r);});
window.addEventListener('message',e=>{const m=e.data;if(!m||m.jsonrpc!=='2.0')return;
  if(m.id!=null&&pend[m.id]&&(('result' in m)||('error' in m))){pend[m.id](('error' in m)?{__error:m.error}:(m.result||{}));delete pend[m.id];return;}
  switch(m.method){
    case 'ui/notifications/tool-input':if(m.params&&m.params.arguments&&m.params.arguments.meeting_id)meetingId=m.params.arguments.meeting_id;break;
    case 'ui/notifications/tool-result':fromResult(m.params);if(!timer&&last&&last.status!=='done')timer=setInterval(refresh,3000);break;
    case 'ui/resource-teardown':if(timer)clearInterval(timer);post({jsonrpc:'2.0',id:m.id,result:{}});break;
  }});
new ResizeObserver(()=>note('ui/notifications/size-changed',{width:document.body.scrollWidth,height:document.body.scrollHeight})).observe(document.body);
(async()=>{
  const r=await Promise.race([req('ui/initialize',{protocolVersion:'2026-01-26',appInfo:{name:'kimteam-board',version:'0.3.1'},appCapabilities:{}}),new Promise(ok=>setTimeout(()=>ok({__error:{message:'응답 없음'}}),8000))]);
  if(r.__error){fail('보드를 열지 못했어요 ('+(r.__error.message||'초기화 거절')+'). 회의는 채팅에서 계속돼요. 명령창에서 kimteam.exe watch 로 같은 회의를 볼 수 있어요.');return;}
  note('ui/notifications/initialized');
})();
</script></body></html>''';
