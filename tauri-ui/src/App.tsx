import {type CSSProperties,useEffect,useLayoutEffect,useRef,useState} from 'react';
import {getCurrentWindow} from '@tauri-apps/api/window';
import {invoke,convertFileSrc} from '@tauri-apps/api/core';
import {listen} from '@tauri-apps/api/event';
import './App.css';

type Clip={id?:string;kind:string;title:string;preview:string;time?:string;source?:string;pinned?:boolean;group?:string;data?:string;payload?:string};
type StoredSettings=Record<string,string>;
const labels={history:'历史',favorites:'收藏',search:'搜索剪贴板',items:'条记录',local:'仅保存存在本机',usage:'使用习惯',privacy:'隐私与存储',author:'作者：class-undefined'};
type Group={name:string;colorIndex:number};
// Geometry of the horizontal scroll indicator, from the list's current scroll metrics.
const readScrollBar=(el:HTMLElement)=>{const max=el.scrollWidth-el.clientWidth;return max<=0?{l:0,w:0,on:false}:{l:el.scrollLeft/el.scrollWidth*100,w:el.clientWidth/el.scrollWidth*100,on:true}};
// Large translucent type glyph drawn behind a card's content: a text label alone reads poorly at a
// glance, and the macOS cards lead each kind with a big symbol (globe / doc / photo).
// Filled heart for the Favorites tab, which replaces the plain text label.
const FAVORITES_GLYPH='M12 20.7l-1.2-1.1C6.1 15.4 3 12.7 3 9.4 3 6.7 5.1 4.6 7.8 4.6c1.4 0 2.9.7 4.2 2 1.3-1.3 2.8-2 4.2-2 2.7 0 4.8 2.1 4.8 4.8 0 3.3-3.1 6-7.8 10.2L12 20.7z';
const KIND_GLYPH:Record<string,string>={text:'M5 6h14M5 10h14M5 14h10M5 18h7',link:'M12 3a9 9 0 100 18 9 9 0 000-18zM3 12h18M12 3c2.6 3 2.6 15 0 18M12 3c-2.6 3-2.6 15 0 18',image:'M3 5h18v14H3zM3 15l5-5 4 4 3-3 6 6M8.5 9.5h.01',file:'M7 3h7l4 4v14H7zM14 3v4h4M10 12h6M10 16h4',code:'M9 8l-4 4 4 4M15 8l4 4-4 4'};
function KindGlyph({kind}:{kind:string}){
 return <svg className="clip-glyph" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={KIND_GLYPH[kind]||KIND_GLYPH.text}/></svg>;
}
// Cards load a page at a time; filtering runs in SQL so search still covers unloaded history.
const PAGE=60;
type ClipPage={clips:Clip[];has_more:boolean};
// Group tab colours, from the macOS design (Theme.boardColors).
const boardColors=['#A99BDD','#80B5A0','#E5AB73','#82ADD3','#DC94AD'];
// Total lookup: stored colorIndex may be absent, non-numeric or negative, and an out-of-range
// index would otherwise yield an undefined colour and an invisible dot.
const boardColor=(i:number)=>boardColors[(Number.isFinite(i)?Math.abs(Math.trunc(i)):0)%boardColors.length];
// Colour a clip's group badge. A clip can outlive its group name only in a corrupt store, so
// falling back to the first colour is fine.
const groupIndexOf=(groups:Group[],name:string|undefined)=>groups.find(g=>g.name===name)?.colorIndex??0;
// `settings.groups` used to be a plain `string[]`; accept both so upgrading does not lose groups.
const parseGroups=(raw:string|undefined):Group[]=>{try{const v=JSON.parse(raw||'[]');if(!Array.isArray(v))return[];return v.map((x,i)=>typeof x==='string'?{name:x,colorIndex:i}:{name:String((x as Group)?.name??''),colorIndex:(n=>Number.isFinite(n)?n:i)(Number((x as Group)?.colorIndex))}).filter(g=>g.name)}catch{return[]}};
// Icons for the empty state, mirroring the macOS view (a clipboard, or a magnifier when searching).
const EMPTY_GLYPH={clipboard:'M9 3h6v3H9zM7 5H5v16h14V5h-2M9 12h6M9 16h4',search:'M10.5 4a6.5 6.5 0 100 13 6.5 6.5 0 000-13zM15.5 15.5L20 20'};
const tr=(zh:boolean,z:string,e:string)=>zh?z:e;
const relativeTime=(raw:string|undefined,zh:boolean)=>{if(!raw)return tr(zh,'刚刚','Just now');const minutes=Math.max(0,Math.floor((Date.now()-new Date(raw).getTime())/60000));if(minutes<1)return tr(zh,'刚刚','Just now');if(minutes<60)return zh?`${minutes}分钟前`:`${minutes} min ago`;const hours=Math.floor(minutes/60);if(hours<24)return zh?`${hours}小时前`:`${hours} hr ago`;const days=Math.floor(hours/24);if(days<365)return zh?`${days}天前`:`${days} days ago`;return zh?`${Math.floor(days/365)}年前`:`${Math.floor(days/365)} years ago`};
const detailedTime=(raw:string|undefined)=>{if(!raw)return '';const d=new Date(raw),now=new Date();return d.getFullYear()===now.getFullYear()?`${d.getMonth()+1}/${d.getDate()} ${d.getHours().toString().padStart(2,'0')}:${d.getMinutes().toString().padStart(2,'0')}`:`${d.getFullYear()}/${d.getMonth()+1}/${d.getDate()}`};
const saveSetting=(key:string,value:string)=>void invoke('set_setting',{key,value}).catch(console.error);
// Panel translucency, driven by a CSS variable so the settings window can retune the main panel
// live. Module-scoped so the settings listener can call it without re-registering every render.
// Cards track the panel with a small offset, keeping their relationship as the panel clears.
const MIN_PANEL_ALPHA=.35;
const applyPanelOpacity=(raw:string|number)=>{const n=Number(raw);if(!Number.isFinite(n))return;const a=Math.min(1,Math.max(MIN_PANEL_ALPHA,n));document.documentElement.style.setProperty('--panel-alpha',String(a));document.documentElement.style.setProperty('--card-alpha',String(Math.min(.98,a+.06)))};
// File clips keep their absolute paths newline-joined in `preview`; \n cannot appear in a Windows filename.
const filePaths=(c:Clip)=>(c.preview||'').split('\n').map(s=>s.trim()).filter(Boolean);
// Copy feedback. Playback is delegated to the `copy_sound` command: the webview suspends audio
// while the window is hidden, which is precisely when this needs to be heard — the panel hides
// immediately after a paste, and captures happen with the panel hidden.
const playCopySound=()=>void invoke('copy_sound').catch(()=>{});
const errorText=(zh:boolean,e:string)=>{const t=(code:string,z:string,en:string)=>e.includes(code)?tr(zh,z,en):null;return t('no_target_window','未记录目标窗口，请用 Alt+V 唤出后重试','No target window — reopen with Alt+V')||t('target_gone','目标窗口已关闭','Target window is gone')||t('modifiers_held','请松开快捷键后重试','Release the hotkey and retry')||t('target_not_foreground','已复制，请手动粘贴','Copied — paste manually')||t('input_blocked','目标应用权限更高，已复制，请手动粘贴','Target runs elevated — copied, paste manually')||t('missing_files','文件已不存在','Files no longer exist')||t('clipboard_busy','剪贴板被占用，请重试','Clipboard busy, retry')||e};

export default function App(){
 const [lang,setLangState]=useState(localStorage.getItem('cliplet-lang')||'zh');
 const [settings,setSettings]=useState(new URLSearchParams(location.search).get('settings')==='1');
 useEffect(()=>{if(getCurrentWindow().label==='settings')setSettings(true)},[]);
 useEffect(()=>{if(getCurrentWindow().label!=='settings')return;const k=(e:KeyboardEvent)=>{if(e.key==='Escape'){e.preventDefault();if(!hotkeyRecording)void invoke('hide_panel')}};window.addEventListener('keydown',k,true);return()=>window.removeEventListener('keydown',k,true)},[]);
 useEffect(()=>{const onChange=(event:Event)=>{const value=event instanceof StorageEvent?event.newValue:(event as CustomEvent<string>).detail;if(value==='zh'||value==='en'){setLangState(value);void invoke('update_tray_language',{language:value})}};window.addEventListener('storage',onChange);window.addEventListener('cliplet-lang-change',onChange);void invoke<StoredSettings>('get_settings').then(s=>{if(s.language==='zh'||s.language==='en'){setLangState(s.language);localStorage.setItem('cliplet-lang',s.language);void invoke('update_tray_language',{language:s.language})}}).catch(()=>{});return()=>{window.removeEventListener('storage',onChange);window.removeEventListener('cliplet-lang-change',onChange)}},[]);
 const setLang=(value:string)=>{setLangState(value);localStorage.setItem('cliplet-lang',value);saveSetting('language',value);void invoke('update_tray_language',{language:value});window.dispatchEvent(new CustomEvent('cliplet-lang-change',{detail:value}))};
 return settings?<Settings zh={lang==='zh'} setLang={setLang}/>:<Main zh={lang==='zh'}/>;
}

function Main({zh}:{zh:boolean}){
 const [clips,setClips]=useState<Clip[]>([]),[query,setQuery]=useState(''),[selected,setSelected]=useState(0),[view,setView]=useState('history'),[groups,setGroups]=useState<Group[]>([]),[addingGroup,setAddingGroup]=useState(false),[confirmGroupDelete,setConfirmGroupDelete]=useState<string|null>(null),[groupName,setGroupName]=useState(''),[directPaste,setDirectPaste]=useState(true),[contextMenu,setContextMenu]=useState<{x:number;y:number;clip?:Clip;group?:string}|null>(null),[confirmClear,setConfirmClear]=useState(false),[hoverPreview,setHoverPreview]=useState<{x:number;y:number;clip:Clip}|null>(null),input=useRef<HTMLInputElement>(null),[toast,setToast]=useState<string|null>(null),toastTimer=useRef<number|undefined>(undefined),modalOpen=useRef<'group'|'groupDelete'|'clear'|'menu'|null>(null);
 // Kept in a ref (synced from an effect, not during render) so the capture-phase Esc handler
 // always sees the current overlay without re-registering. The window listener runs BEFORE a
 // modal's own React handler, so Esc has to be routed here — a backdrop-level handler would
 // never fire for the confirm dialog, which has no autofocused child to hold focus.
 useEffect(()=>{modalOpen.current=addingGroup?'group':confirmGroupDelete?'groupDelete':confirmClear?'clear':contextMenu?'menu':null},[addingGroup,confirmGroupDelete,confirmClear,contextMenu]);
 const notify=(text:string)=>{setToast(text);window.clearTimeout(toastTimer.current);toastTimer.current=window.setTimeout(()=>setToast(null),2600)};
 // Context-menu placement. The menu's height depends on its contents, so a fixed clamp let it run
 // past the window's bottom edge — which is exactly where the taskbar begins, making the menu look
 // like the taskbar was covering it. Measured instead, and flipped above the cursor when it does not
 // fit below. useLayoutEffect so the correction lands before the browser paints.
 // Written straight to the DOM rather than through state: this runs on every right-click, and a
 // state round-trip would re-render the whole card list just to nudge a menu. React applies the
 // inline style props before layout effects run, so this value is the one that sticks.
 const menuRef=useRef<HTMLDivElement|null>(null);
 useLayoutEffect(()=>{
  const el=menuRef.current;if(!el||!contextMenu)return;
  const r=el.getBoundingClientRect(),gap=8;
  el.style.left=(contextMenu.x+r.width+gap>window.innerWidth?Math.max(gap,window.innerWidth-gap-r.width):contextMenu.x)+'px';
  el.style.top=(contextMenu.y+r.height+gap>window.innerHeight?Math.max(gap,contextMenu.y-r.height):contextMenu.y)+'px';
 },[contextMenu]);
 // Hiding is immediate — no exit animation. Clearing `entering` here also means a quick hide then
 // re-show replays the entrance animation instead of finding the class already applied.
 const hidePanel=()=>{setEntering(false);void invoke('hide_panel')};
 // The "+" tooltip is rendered outside <nav> (which scrolls, and so would clip it) and anchored
 // to the button's viewport rect instead.
 // Hover preview lifetime. The pointer has to be able to travel from a card onto the preview
 // panel to scroll it, so leaving a card only schedules the dismissal; entering the panel cancels
 // it. Keep POPOVER_H in sync with .clip-popover-floating's max-height in App.css.
 const [tip,setTip]=useState({x:0,y:0,on:false,text:''});
 const POPOVER_H=400,POPOVER_W=340,hoverTimer=useRef<number|undefined>(undefined);
 // Place the popover on whichever side has room rather than clamping it: a clamped position would
 // slide it back under the pointer, and since it is interactive it would then swallow the pointer
 // and block clicking the card that was just hovered.
 const popLeft=(x:number)=>x+14+POPOVER_W<=window.innerWidth?x+14:Math.max(0,x-14-POPOVER_W);
 const popTop=(y:number)=>y+14+POPOVER_H<=window.innerHeight?y+14:Math.max(0,y-14-POPOVER_H);
 const showPopover=(clip:Clip,x:number,y:number)=>{window.clearTimeout(hoverTimer.current);setHoverPreview({x,y,clip})};
 const hidePopoverSoon=()=>{window.clearTimeout(hoverTimer.current);hoverTimer.current=window.setTimeout(()=>setHoverPreview(null),160)};
 // `text` is optional so the hiding call can omit it: keeping the previous label means the fade-out
 // shows the same words instead of an empty bubble.
 const tipFrom=(el:HTMLElement,on:boolean,text?:string)=>{const r=el.getBoundingClientRect();setTip(prev=>({x:r.left+r.width/2,y:r.bottom+7,on,text:text??prev.text}))};
 // The hover preview only earns its place when the card actually hid something. Images are
 // excluded: their "preview" is an internal [image:WxH:hash] marker, not omitted content.
 const bodyIsClipped=(body:Element|null)=>{
  if(!body)return false;
  const p=body.querySelector('p');
  if(p&&(p.scrollHeight>p.clientHeight+1||p.scrollWidth>p.clientWidth+1))return true;
  const files=body.querySelector('.clip-files');
  if(files)return files.scrollHeight>files.clientHeight+1||Array.from(files.querySelectorAll('.clip-file-name')).some(n=>n.scrollWidth>n.clientWidth+1);
  return false;
 };
 // `clips` is already the server-filtered page, so no client-side filtering remains.
 const [hotkey,setHotkey]=useState('Alt+V'),[hasMore,setHasMore]=useState(false),[loadingMore,setLoadingMore]=useState(false),[bar,setBar]=useState({l:0,w:0,on:false});
 const offsetRef=useRef(0),reqRef=useRef(0),loadingRef=useRef(false),filterRef=useRef({view,query}),listRef=useRef<HTMLElement|null>(null),barTrackRef=useRef<HTMLDivElement|null>(null),[entering,setEntering]=useState(false);
 // Drag the scroll indicator. A 4px capsule is far too small to grab, so the strip is given a
 // taller transparent hit area (see .hscroll in App.css) and dragging is mapped back to scrollLeft.
 // The scroll events this produces drive the usual onScroll path, which is what moves the thumb.
 const onBarDown=(e:React.MouseEvent)=>{
   const el=listRef.current,track=barTrackRef.current;
   if(!el||!track)return;
   e.preventDefault();e.stopPropagation();
   const rect=track.getBoundingClientRect();
   const maxScroll=el.scrollWidth-el.clientWidth;
   if(maxScroll<=0||rect.width<=0)return;
   const ratio=el.scrollWidth/rect.width;
   const thumbW=rect.width*(el.clientWidth/el.scrollWidth);
   const localX=e.clientX-rect.left;
   const thumbLeft=el.scrollLeft/el.scrollWidth*rect.width;
   // Pressing the track rather than the thumb centres the thumb under the pointer first.
   if(localX<thumbLeft||localX>thumbLeft+thumbW){
     el.scrollLeft=Math.min(Math.max(0,(localX-thumbW/2)*ratio),maxScroll);
   }
   const startX=e.clientX,startLeft=el.scrollLeft;
   const move=(ev:MouseEvent)=>{el.scrollLeft=Math.min(Math.max(0,startLeft+(ev.clientX-startX)*ratio),maxScroll)};
   const up=()=>{window.removeEventListener('mousemove',move);window.removeEventListener('mouseup',up)};
   window.addEventListener('mousemove',move);
   window.addEventListener('mouseup',up);
 };
 // The page stays loaded while the window is hidden, so the webview cannot tell on its own that
 // it was just revealed — Rust emits this to drive the entrance animation.
 useEffect(()=>{let timer=0;let unlisten:(()=>void)|undefined;void listen('panel-shown',()=>{setEntering(true);window.clearTimeout(timer);timer=window.setTimeout(()=>setEntering(false),320)}).then(fn=>{unlisten=fn}).catch(()=>{});return()=>{window.clearTimeout(timer);unlisten?.()}},[]);
 // The settings window is a separate webview, so a localStorage write there reaches this one as a
 // `storage` event — the same channel the language toggle already uses.
 useEffect(()=>{const onStorage=(e:StorageEvent)=>{if(e.key==='cliplet-panel-alpha'&&e.newValue)applyPanelOpacity(e.newValue)};window.addEventListener('storage',onStorage);return()=>window.removeEventListener('storage',onStorage)},[]);
 // The indicator stays visible whenever there is overflow; only its position tracks scrolling.
 useEffect(()=>{const el=listRef.current;if(el)setBar(readScrollBar(el))},[clips]);
 useEffect(()=>{const onResize=()=>{const el=listRef.current;if(el)setBar(readScrollBar(el))};window.addEventListener('resize',onResize);return()=>window.removeEventListener('resize',onResize)},[]);
 useEffect(()=>{filterRef.current={view,query}},[view,query]);
 // Reset-and-reload whenever the filter changes. The generation counter discards responses from
 // superseded requests, which matters because the query reloads as the user types.
 useEffect(()=>{const id=++reqRef.current;const timer=window.setTimeout(async()=>{try{const page=await invoke<ClipPage>('history',{view,query,limit:PAGE,offset:0});if(id!==reqRef.current)return;offsetRef.current=page.clips.length;setHasMore(page.has_more);setSelected(0);
   setClips(page.clips)}catch(error){console.error('failed to load history',error)}},query?140:0);return()=>window.clearTimeout(timer)},[view,query]);
 const loadMore=async()=>{if(loadingRef.current||!hasMore)return;loadingRef.current=true;const id=reqRef.current;setLoadingMore(true);try{const offset=offsetRef.current;const page=await invoke<ClipPage>('history',{view,query,limit:PAGE,offset});if(id!==reqRef.current)return;offsetRef.current=offset+page.clips.length;setHasMore(page.has_more);setClips(prev=>[...prev,...page.clips])}catch(error){console.error('failed to load more history',error)}finally{loadingRef.current=false;setLoadingMore(false)}};
 useEffect(()=>{void invoke<StoredSettings>('get_settings').then(s=>{setGroups(parseGroups(s.groups));setDirectPaste(s.direct_paste!=='false');if(s.panel_opacity)applyPanelOpacity(s.panel_opacity)}).catch(()=>{});let unlisten:(()=>void)|undefined;void invoke<string>('read_hotkey').then(setHotkey).catch(()=>{});void listen('clipboard-changed',async()=>{try{const stored=await invoke<Clip|null>('capture');if(stored){
   // Splice the new clip in rather than re-querying the whole history on every copy.
   const {view:v,query:q}=filterRef.current;
   if((v==='favorites'?stored.pinned:v==='history'||stored.group===v)&&(`${stored.title}${stored.preview}${stored.source||''}`).toLowerCase().includes(q.toLowerCase())){setClips(prev=>[stored,...prev]);offsetRef.current+=1}
   playCopySound()}}catch(error){console.error('clipboard capture failed',error)}}).then(fn=>{unlisten=fn}).catch(error=>console.error('clipboard listener registration failed',error));return()=>{unlisten?.()}},[]);
 const paste=async(c:Clip)=>{setHoverPreview(null);try{if(c.kind==='file')await invoke('copy_files',{paths:filePaths(c)});else if(c.kind==='image'&&c.data)await invoke('copy_image',{path:c.data});else await invoke('copy_text',{text:c.preview});playCopySound();if(directPaste)await invoke('paste_to_target');else hidePanel()}catch(e){await invoke('show_panel').catch(()=>{});notify(errorText(zh,String(e)))}};
 useEffect(()=>{const k=(e:KeyboardEvent)=>{if(e.key==='Escape'){const m=modalOpen.current;if(m==='group'){setAddingGroup(false);return}if(m==='groupDelete'){setConfirmGroupDelete(null);return}if(m==='clear'){setConfirmClear(false);return}if(m==='menu'){setContextMenu(null);return}hidePanel();return}if(e.ctrlKey&&e.key.toLowerCase()==='f'){e.preventDefault();input.current?.focus({preventScroll:true});input.current?.select();return}
  // Registered on window with capture, so this runs before a field's own handler and cannot be
  // stopped by preventDefault there. Without the guard below, Enter while typing fell through to
  // the paste branch — committing a new group name copied a card and hid the panel — and the arrow
  // keys moved card selection instead of the text caret.
  const t=e.target as HTMLElement|null,typing=!!t&&(t.tagName==='INPUT'||t.tagName==='TEXTAREA'||t.isContentEditable);
  if(typing){
    // Enter stays a "paste the top match" accelerator in the search box; in every other field it
    // belongs to that field.
    if(t===input.current&&e.key==='Enter'&&!e.ctrlKey&&!e.altKey&&clips[selected])void paste(clips[selected]);
    return;
  }
  if(e.key==='ArrowRight'||e.key==='ArrowDown')setSelected(i=>Math.min(i+1,Math.max(0,clips.length-1)));if(e.key==='ArrowLeft'||e.key==='ArrowUp')setSelected(i=>Math.max(i-1,0));if(e.key==='Enter'&&clips[selected])void paste(clips[selected])};window.addEventListener('keydown',k,true);return()=>window.removeEventListener('keydown',k,true)},[clips,selected,directPaste]);
 const clearClipboard=()=>{setConfirmClear(true);setContextMenu(null)}; const confirmClearClipboard=async()=>{try{await invoke('clear_history');setClips(a=>a.filter(c=>c.pinned))}catch(error){console.error('failed to clear clipboard history',error)}finally{setConfirmClear(false)}};
 const inspect=()=>{void invoke('open_devtools');setContextMenu(null)};
 const contextCopy=async()=>{const c=contextMenu?.clip;if(c){setContextMenu(null);try{if(c.kind==='file')await invoke('copy_files',{paths:filePaths(c)});else if(c.kind==='image'&&c.data)await invoke('copy_image',{path:c.data});else await invoke('copy_text',{text:c.preview});playCopySound()}catch(e){notify(errorText(zh,String(e)))}}};
 const contextPaste=async()=>{if(contextMenu?.clip){const c=contextMenu.clip;setContextMenu(null);await paste(c)}};
 // Matches the macOS card menu, which deletes without a confirmation step. The offset is decremented
 // so the next page request still starts where the loaded rows actually end.
 const deleteClip=async(c:Clip)=>{setContextMenu(null);if(!c.id)return;try{await invoke('delete_clip',{id:c.id});setClips(prev=>prev.filter(x=>x.id!==c.id));offsetRef.current=Math.max(0,offsetRef.current-1);setSelected(i=>Math.max(0,i-1))}catch(e){notify(errorText(zh,String(e)))}};
 // Two variants, matching the macOS "删除分组（保留内容）" plus its destructive counterpart:
 // keeping the clips only clears their grouping (clear_clip_group sets group_name to NULL, so they
 // stay in history), while discarding them deletes the rows and their cached images outright.
 const deleteGroup=async(group:string,keepClips:boolean)=>{
  setContextMenu(null);setConfirmGroupDelete(null);
  const next=groups.filter(g=>g.name!==group);
  setGroups(next);saveSetting('groups',JSON.stringify(next));
  if(view===group)setView('history');
  try{
    if(keepClips){await invoke('clear_clip_group',{group});setClips(prev=>prev.map(c=>c.group===group?{...c,group:undefined}:c))}
    else{
      await invoke('delete_group_and_clips',{group});
      const kept=clips.filter(c=>c.group!==group);
      offsetRef.current=Math.max(0,offsetRef.current-(clips.length-kept.length));
      setClips(kept);setSelected(s=>Math.min(s,Math.max(0,kept.length-1)));
    }
  }catch(e){notify(errorText(zh,String(e)))}
 };
 // max+1 rather than length: after deleting a group, length would reuse an index and make
 // neighbouring tabs share a colour.
 // Always closes the inline field, so Enter on an empty name just cancels — same as Esc.
 const createGroup=()=>{setAddingGroup(false);const n=groupName.trim();if(!n)return;const exists=groups.some(g=>g.name===n);const next=exists?groups:[...groups,{name:n,colorIndex:groups.length?Math.max(...groups.map(g=>g.colorIndex))+1:0}];setGroups(next);saveSetting('groups',JSON.stringify(next));setView(n)};
 const togglePinned=async(c:Clip)=>{const pinned=!c.pinned;setClips(a=>a.map(x=>x.id===c.id?{...x,pinned}:x));if(c.id)await invoke('set_pinned',{id:c.id,pinned}).catch(()=>{})};
 const setGroup=async(c:Clip,group:string)=>{setClips(a=>a.map(x=>x.id===c.id?{...x,group:group||undefined}:x));if(c.id)await invoke('set_clip_group',{id:c.id,group:group||null}).catch(()=>{})};
 const kindLabel=(k:string)=>zh?(({text:'文本',link:'链接',image:'图片',html:'HTML',rtf:'RTF',file:'文件'} as Record<string,string>)[k]||k):k.toUpperCase();
 return <main className={'shell'+(entering?' enter':'')} onClick={()=>setContextMenu(null)} onContextMenu={e=>{e.preventDefault();setContextMenu({x:e.clientX,y:e.clientY})}}><header className="topbar"><div className="brand"><span className="brand-mark">C</span><strong>Cliplet</strong></div><nav><button className={view==='history'?'active':''} onClick={()=>setView('history')}>{tr(zh,labels.history,'History')}</button><button className={'nav-heart-btn'+(view==='favorites'?' active':'')} onClick={()=>setView('favorites')} aria-label={tr(zh,labels.favorites,'Favorites')} onMouseEnter={e=>tipFrom(e.currentTarget,true,tr(zh,labels.favorites,'Favorites'))} onMouseLeave={e=>tipFrom(e.currentTarget,false)} onFocus={e=>tipFrom(e.currentTarget,true,tr(zh,labels.favorites,'Favorites'))} onBlur={e=>tipFrom(e.currentTarget,false)}><svg className="nav-heart" viewBox="0 0 24 24" aria-hidden="true"><path d={FAVORITES_GLYPH}/></svg></button>{groups.map(g=><button className={view===g.name?'active':''} onClick={()=>setView(g.name)} onContextMenu={e=>{e.preventDefault();e.stopPropagation();setContextMenu({x:e.clientX,y:e.clientY,group:g.name})}} key={g.name}><span className="nav-group-dot" style={{background:boardColor(g.colorIndex)}}/>{g.name}</button>)}{addingGroup?<input className="nav-group-input" autoFocus value={groupName} maxLength={40} onChange={e=>setGroupName(e.target.value)} onKeyDown={e=>{if(e.key==='Enter'){e.preventDefault();createGroup()}if(e.key==='Escape'){e.preventDefault();setAddingGroup(false)}}} onBlur={()=>setAddingGroup(false)} placeholder={tr(zh,'分组名称','Group name')} aria-label={tr(zh,'新建分组','New group')}/>:<button className="nav-add" aria-label={tr(zh,'新建分组','New group')} onClick={()=>{setGroupName('');setAddingGroup(true)}} onMouseEnter={e=>tipFrom(e.currentTarget,true,tr(zh,'新建分组','New group'))} onMouseLeave={e=>tipFrom(e.currentTarget,false)} onFocus={e=>tipFrom(e.currentTarget,true,tr(zh,'新建分组','New group'))} onBlur={e=>tipFrom(e.currentTarget,false)}>+</button>}</nav><div className="search"><input ref={input} value={query} onChange={e=>setQuery(e.target.value)} placeholder={tr(zh,labels.search,'Search clipboard')}/></div><button onClick={()=>void invoke('open_settings')}>{tr(zh,'设置','Settings')}</button></header>{tip.x>0&&<div className={'nav-tip'+(tip.on?' on':'')} style={{left:tip.x,top:tip.y}}>{tip.text}</div>}<div className="subbar">{clips.length}{hasMore?'+':''} {tr(zh,labels.items,'items')}</div><div className="list-wrap"><section className="list" ref={listRef} onWheel={e=>{if(Math.abs(e.deltaY)>Math.abs(e.deltaX)){e.currentTarget.scrollLeft+=e.deltaY;e.preventDefault()}}} onScroll={e=>{const el=e.currentTarget;setBar(readScrollBar(el));if(el.scrollLeft+el.clientWidth>=el.scrollWidth-600)void loadMore()}}>{clips.map((c,i)=><article className={`clip ${c.kind} ${i===selected?'selected':''}`} key={c.id||i} onMouseEnter={e=>{setSelected(i);if(bodyIsClipped(e.currentTarget.querySelector('.clip-body')))showPopover(c,e.clientX,e.clientY)}} onMouseLeave={hidePopoverSoon} onContextMenu={e=>{e.preventDefault();e.stopPropagation();setHoverPreview(null);setContextMenu({x:e.clientX,y:e.clientY,clip:c})}} onClick={()=>void paste(c)}><div className="clip-head"><div className={`type-icon ${c.kind}`}>{c.kind==='link'?'L':c.kind==='image'?'I':c.kind==='file'?'F':'T'}</div><div className="clip-source"><strong>{c.source||tr(zh,'未知应用','Unknown app')}</strong><small>{kindLabel(c.kind)}</small></div>{c.group&&<span className="clip-badge" style={{background:boardColor(groupIndexOf(groups,c.group))}} title={c.group}>{c.group}</span>}</div><div className="clip-body"><KindGlyph kind={c.kind}/><>{c.kind==='file'?<div className="clip-files">{filePaths(c).slice(0,3).map((p,i)=><div className="clip-file-name" key={i}>{p.split(/[\\/]/).pop()}</div>)}{filePaths(c).length>3&&<div className="clip-file-more">+{filePaths(c).length-3}</div>}</div>:c.kind==='image'&&c.data?<img className="clip-thumb" src={convertFileSrc(c.data)} alt={tr(zh,'剪贴板图片','Clipboard image')}/>:<p>{c.preview}</p>}</></div><div className="clip-meta"><time>{relativeTime(c.time,zh)}</time></div></article>)}</section>{!clips.length&&<div className="list-empty"><svg className="empty-icon" viewBox="0 0 24 24" aria-hidden="true"><path d={query?EMPTY_GLYPH.search:EMPTY_GLYPH.clipboard}/></svg><h2>{query?tr(zh,'暂时没有找到内容','Nothing found'):view==='history'?tr(zh,'从一次复制开始。','Start with a copy.'):tr(zh,'把值得留下的，放在这里。','Keep what matters here.')}</h2><p>{query?tr(zh,'试试其他关键词，或清除筛选。','Try another keyword, or clear the filters.'):view==='history'?tr(zh,`复制文本、链接或图片，Cliplet 会为你记住。\n按 ${hotkey} 随时唤回。`,`Copy text, links or images and Cliplet remembers them.\nPress ${hotkey} to bring them back.`):tr(zh,'在「历史」里的卡片上右键，收藏或移到这个分组。','Right-click a clip in History to pin it or move it into this group.')}</p>{query&&<button onClick={()=>setQuery('')}>{tr(zh,'清除筛选','Clear filters')}</button>}</div>}<div className={'list-edge left'+(bar.on&&bar.l>0.5?' on':'')}/><div className={'list-edge right'+(bar.on&&bar.l+bar.w<99.5?' on':'')}/><div className={'hscroll'+(bar.on?' on':'')} ref={barTrackRef} onMouseDown={onBarDown}><div className="hscroll-thumb" style={{left:bar.l+'%',width:bar.w+'%'}}/></div></div><footer className="status"><span>{tr(zh,labels.local,'Stored locally')}{loadingMore?tr(zh,' · 加载中…',' · Loading…'):''}</span><span className="status-hint"><kbd>Esc</kbd>{tr(zh,'隐藏',' hides')}</span></footer>{contextMenu&&<div className="context-menu" ref={menuRef} style={{left:contextMenu.x+'px',top:contextMenu.y+'px'}} onClick={e=>e.stopPropagation()}>{contextMenu.clip&&<><button onClick={()=>void contextCopy()}>{tr(zh,'复制','Copy')}</button><button onClick={()=>void contextPaste()}>{tr(zh,'粘贴','Paste')}</button><button onClick={()=>{void togglePinned(contextMenu.clip!);setContextMenu(null)}}>{tr(zh,'收藏/取消收藏','Pin / unpin')}</button><div className="submenu-wrap"><button className="submenu-trigger" disabled={!groups.length}>{tr(zh,'移到分组','Move to group')}<span className="submenu-chevron">›</span></button><div className={'submenu-flyout'+(window.innerWidth-contextMenu.x<340?' left':'')}><button onClick={()=>{const c=contextMenu!.clip!;setContextMenu(null);void setGroup(c,'')}}>{tr(zh,'不分组','No group')}</button>{groups.map(g=><button key={g.name} disabled={contextMenu!.clip!.group===g.name} onClick={()=>{const c=contextMenu!.clip!;setContextMenu(null);void setGroup(c,g.name)}}><span className="nav-group-dot" style={{background:boardColor(g.colorIndex)}}/>{g.name}</button>)}{!groups.length&&<button disabled>{tr(zh,'暂无分组','No groups yet')}</button>}</div></div><button className="context-danger" onClick={()=>void deleteClip(contextMenu.clip!)}>{tr(zh,'删除这条','Delete this clip')}</button></>}{contextMenu.group&&<><button onClick={()=>void deleteGroup(contextMenu.group!,true)}>{tr(zh,'删除分组（保留内容）','Delete group (keeps clips)')}</button><button className="context-danger" onClick={()=>{setConfirmGroupDelete(contextMenu.group!);setContextMenu(null)}}>{tr(zh,'删除分组（连同内容）','Delete group with clips')}</button></>}{(contextMenu.clip||contextMenu.group)&&<div className="context-sep"/>}<button onClick={()=>void clearClipboard()}>{tr(zh,'清理剪贴板','Clear clipboard')}</button><button onClick={inspect}>{tr(zh,'检查','Inspect')}</button></div>}{confirmGroupDelete&&<div className="group-modal-backdrop" onMouseDown={()=>setConfirmGroupDelete(null)}><div className="group-modal" onMouseDown={e=>e.stopPropagation()}><h2>{tr(zh,'删除分组及内容','Delete group and clips')}</h2><p>{tr(zh,`将删除分组「${confirmGroupDelete}」及其中的全部内容，此操作不可撤销。`,`Deletes the group “${confirmGroupDelete}” and everything in it. This cannot be undone.`)}</p><div className="group-modal-actions"><button onClick={()=>setConfirmGroupDelete(null)}>{tr(zh,'取消','Cancel')}</button><button className="danger" onClick={()=>void deleteGroup(confirmGroupDelete,false)}>{tr(zh,'删除','Delete')}</button></div></div></div>}{confirmClear&&<div className="group-modal-backdrop" onMouseDown={()=>setConfirmClear(false)}><div className="group-modal" onMouseDown={e=>e.stopPropagation()}><h2>{tr(zh,'清理剪贴板','Clear clipboard')}</h2><p>{tr(zh,'确定要清理未收藏的剪贴板记录吗？','Clear all unpinned clipboard history?')}</p><div className="group-modal-actions"><button onClick={()=>setConfirmClear(false)}>{tr(zh,'取消','Cancel')}</button><button className="primary" onClick={()=>void confirmClearClipboard()}>{tr(zh,'确认清理','Clear')}</button></div></div></div>}{hoverPreview&&<div className="clip-popover-floating" onMouseEnter={()=>window.clearTimeout(hoverTimer.current)} onMouseLeave={hidePopoverSoon} style={{left:popLeft(hoverPreview.x),top:popTop(hoverPreview.y)}}><time>{detailedTime(hoverPreview.clip.time)}</time><div>{hoverPreview.clip.preview}</div></div>}{toast&&<div className="toast">{toast}</div>}</main>;
}

// Module-scoped so App's capture-phase Escape handler — which would otherwise close the settings
// window — can defer to an in-progress shortcut recording.
let hotkeyRecording=false;
function Settings({zh,setLang}:{zh:boolean;setLang:(v:string)=>void}){
 const [tab,setTab]=useState<'general'|'about'>('general'),[toggles,setToggles]=useState([true,true,true]),[retention,setRetention]=useState('month'),[opacity,setOpacity]=useState(.72),[hotkey,setHotkey]=useState(''),[recording,setRecording]=useState(false),[hotkeyError,setHotkeyError]=useState<string|null>(null);
 useEffect(()=>{void invoke<StoredSettings>('get_settings').then(s=>{setToggles([s.launch_at_login!=='false',s.record_clipboard!=='false',s.direct_paste!=='false']);setRetention(s.history_retention||'month');if(s.panel_opacity)setOpacity(Number(s.panel_opacity))}).catch(()=>{});void invoke<string>('read_hotkey').then(setHotkey).catch(()=>{})},[]);
 useEffect(()=>{hotkeyRecording=recording;return()=>{hotkeyRecording=false}},[recording]);
 // Tell the backend to ignore the global hotkey while capturing, so pressing the current shortcut
 // to re-enter it does not also summon the panel. Reset on unmount so closing the settings window
 // mid-recording cannot leave the hotkey dead.
 useEffect(()=>{void invoke('set_hotkey_recording',{recording}).catch(()=>{});return()=>{void invoke('set_hotkey_recording',{recording:false}).catch(()=>{})}},[recording]);
 // Build a Tauri accelerator from the pressed keys. At least one modifier is required, otherwise a
 // bare letter would be captured as a global hotkey and swallow that key everywhere.
 const acceleratorFrom=(e:React.KeyboardEvent):string|null=>{
   const mods=[e.ctrlKey?'Ctrl':null,e.altKey?'Alt':null,e.shiftKey?'Shift':null,e.metaKey?'Super':null].filter(Boolean) as string[];
   const c=e.code;let key:string|null=null;
   if(/^Key[A-Z]$/.test(c))key=c.slice(3);
   else if(/^Digit[0-9]$/.test(c))key=c.slice(5);
   else if(/^F([1-9]|1[0-9]|2[0-4])$/.test(c))key=c;
   else if(c.startsWith('Arrow'))key=c.slice(5);
   else if(c==='Space'||c==='Tab'||c==='Enter')key=c;
   return key&&mods.length?[...mods,key].join('+'):null;
 };
 const recordHotkey=async(e:React.KeyboardEvent)=>{
   // The button keeps focus after a click, so without this guard any later keypress would rebind
   // the hotkey while the recorder is not armed.
   if(!recording)return;
   e.preventDefault();e.stopPropagation();
   if(e.key==='Escape'){setRecording(false);return}
   // Delete/Backspace restores the default, matching the macOS recorder.
   if(e.key==='Delete'||e.key==='Backspace'){
     try{await invoke('set_hotkey',{accelerator:'Alt+V'});setHotkey('Alt+V');setHotkeyError(null)}catch{setHotkeyError(tr(zh,'该快捷键已被其他应用占用','That shortcut is taken'))}
     setRecording(false);return;
   }
   const accelerator=acceleratorFrom(e);
   if(!accelerator){setHotkeyError(tr(zh,'请至少配合一个修饰键（Ctrl / Alt / Shift）','Use at least one modifier (Ctrl / Alt / Shift)'));return}
   try{
     await invoke('set_hotkey',{accelerator});
     setHotkey(accelerator);setHotkeyError(null);setRecording(false);
   }catch(error){
     // The backend keeps the previous binding on failure, so show the stored value again.
     setHotkeyError(String(error).includes('hotkey_taken')?tr(zh,'该快捷键已被其他应用占用','That shortcut is taken by another app'):tr(zh,'快捷键无效','Invalid shortcut'));
     void invoke<string>('read_hotkey').then(setHotkey).catch(()=>{});
   }
 };
 const toggle=(i:number)=>{const next=toggles.map((v,j)=>j===i?!v:v);setToggles(next);saveSetting(['launch_at_login','record_clipboard','direct_paste'][i],String(next[i]));};
 const settingRows=[['登录时启动','Launch at login'],['记录剪贴板','Record clipboard'],['直接粘贴到当前应用','Paste into active app']];
 return <main className="settings-window"><nav className="settings-tabs"><button className={tab==='general'?'active':''} onClick={()=>setTab('general')}>{tr(zh,'常规','General')}</button><button className={tab==='about'?'active':''} onClick={()=>setTab('about')}>{tr(zh,'关于','About')}</button></nav>{tab==='general'?<><section className="settings-card"><h3>{tr(zh,labels.usage,'Usage')}</h3>{settingRows.map((x,i)=><label className="setting-row" key={x[0]}>{tr(zh,x[0],x[1])}<button type="button" aria-pressed={toggles[i]} className={'switch '+(toggles[i]?'on':'')} onClick={()=>toggle(i)}><span/></button></label>)}<label className="setting-row">{tr(zh,'语言','Language')}<select value={zh?'zh':'en'} onChange={e=>setLang(e.target.value)}><option value="zh">中文</option><option value="en">English</option></select></label><label className="setting-row">{tr(zh,'面板透明度','Panel opacity')}<span className="range-wrap"><input type="range" min="35" max="100" value={Math.round(opacity*100)} style={{'--fill':(Math.round(opacity*100)-35)/65*100+'%'} as CSSProperties} onChange={e=>{const v=Number(e.target.value)/100;setOpacity(v);applyPanelOpacity(v);localStorage.setItem('cliplet-panel-alpha',String(v))}} onPointerUp={e=>saveSetting('panel_opacity',String(Number(e.currentTarget.value)/100))} onKeyUp={e=>saveSetting('panel_opacity',String(Number(e.currentTarget.value)/100))}/><span className="range-value">{Math.round(opacity*100)}%</span></span></label></section><section className="settings-card"><h3>{tr(zh,'快捷键','Shortcuts')}</h3><label className="setting-row">{tr(zh,'唤出剪贴板','Open clipboard')}<button type="button" className={'hotkey-recorder'+(recording?' recording':'')} onClick={()=>{setRecording(true);setHotkeyError(null)}} onKeyDown={e=>void recordHotkey(e)} onBlur={()=>setRecording(false)}>{recording?tr(zh,'请按新快捷键…','Press new shortcut…'):hotkey||'—'}</button></label>{hotkeyError?<p className="hotkey-error">{hotkeyError}</p>:<p className="hotkey-hint">{tr(zh,'需含至少一个修饰键；Delete 恢复默认。','Include a modifier; Delete restores the default.')}</p>}</section><section className="settings-card"><h3>{tr(zh,labels.privacy,'Privacy & storage')}</h3><label className="setting-row">{tr(zh,'历史保留','History retention')}<select value={retention} onChange={e=>{setRetention(e.target.value);saveSetting('history_retention',e.target.value)}}><option value="day">{tr(zh,'一天','1 day')}</option><option value="week">{tr(zh,'一周','1 week')}</option><option value="month">{tr(zh,'一个月','1 month')}</option><option value="never">{tr(zh,'永久','Forever')}</option></select></label></section></>:<section className="about-block about-tab"><img className="author-avatar" src="https://github.com/class-undefined.png?size=160" alt="class-undefined"/><h2>{tr(zh,'关于 Cliplet','About Cliplet')}</h2><p>Cliplet 0.1.0</p><p>{labels.author}</p><a href="https://github.com/class-undefined">github.com/class-undefined</a><small>{tr(zh,'剪贴板内容仅保存在本机。','Clipboard content stays on this device.')}</small></section>}</main>;
}
