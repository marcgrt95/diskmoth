'use strict';

// Artificial stacks with invented names, in the shape StackDesk.State sends.
const g = 1e9, now = 1797188400, day = 86400;
const bars = Array.from({length:46}, (_,i) => ({from:now-(46-i)*day/2.6-(i%5)*2700,to:now-(46-i)*day/2.6-(i%5)*2700,count:1,
  bytes:Math.round((.42+.5*((i*7)%11)/11+(i>30?.35:0))*g),name:`lauf-${String(112+i).padStart(4,'0')}`}));
const skip = new Set([3,11,19,27]);
const option = keep => {
  const kept = bars.map((_,i)=>i>=bars.length-keep ? 1 : 0), go = bars.map((b,i)=>kept[i]||skip.has(i)||i>41 ? 0 : Math.round(b.bytes*(i%4 ? .92 : 1)));
  if (keep === 1) for (const i of [42,43,44]) go[i] = Math.round(bars[i].bytes*.9);
  if (keep === 5) go[41] = 0;
  const gain = go.reduce((a,b)=>a+b,0);
  return {keep,units:go.filter(Boolean).length,gain,possible:keep===3 ? .8*g : 0,left:41.6*g-gain,go,wait:bars.map((b,i)=>skip.has(i)?b.bytes:0),kept,goCount:go.map(n=>n?1:0),proof:go.map((n,i)=>n?(i%6===0?'archived':'superseded'):null)};
};
const options = [1,3,5].map(option), mine = options[1];
const curve = Array.from({length:20},(_,i)=>({at:now-(19-i)*day,bytes:Math.round(41.6*g*Math.pow(i/19,1.7))}));
const item = (id,title,place,bytes,extra) => ({id,title,place,sign:'pile',count:24,bytes,own:bytes*.6,ownUpper:false,ownPartial:false,ownLoose:null,fresh:1.4*g,freshUpper:false,since:now-19*day,growth:2.1*g,curve:curve.map(p=>({...p,bytes:p.bytes*bytes/(41.6*g)})),keep:3,silent:false,
  gain:0,possible:0,units:0,options:[],checkedAt:now-600,proofs:[],held:[],kept:[],keptCount:0,unique:[],uniqueCount:0,waits:0,laterGain:0,...extra});
const first = item('st_a','Prüfläufe von Nordlicht','/Users/muster/Documents/nordlicht/pruefung',41.6*g,{count:46,growth:9.8*g,own:33.1*g,fresh:6.2*g,freshUpper:true,gain:mine.gain,possible:mine.possible,units:mine.units,packageID:'s_1',options,
  proofs:[{proof:'superseded',count:32,bytes:mine.gain*.82},{proof:'archived',count:6,bytes:mine.gain*.18}],
  held:[{reason:'session_active',count:4,bytes:2.6*g,until:null,projects:['Nordlicht']},{reason:'keep',count:1,bytes:.7*g,until:null,projects:[]}],
  kept:['lauf-0157','lauf-0156','lauf-0155'],keptCount:3,waits:4,laterGain:mine.gain+1.9*g,latest:'lauf-0157',origin:{client:'codex',tasks:12,count:39,of:46,bytes:14.4*g},
  unique:['/Users/muster/Documents/nordlicht/pruefung/lauf-0115/notiz.md','/Users/muster/Documents/nordlicht/pruefung/lauf-0123/vergleich.png'],uniqueCount:7,
  bars,unit:'package',beyond:0,picks:bars.map((b,i)=>({path:'/Users/muster/Documents/nordlicht/pruefung/'+b.name,name:b.name,at:Math.round(b.from),bytes:b.bytes,kept:i>42,proven:mine.go[i]>0})).reverse()});
const stacks = {state:'ready',items:[first,
  item('st_b','Fassungen von Pendel','/Users/muster/Downloads/pendel-export',18.2*g,{gain:9.4*g,packageID:'s_2',options:[{keep:3,units:12,gain:9.4*g,possible:0,left:8.8*g}]}),
  item('st_c','Reste des Tests „Fernglas“','/private/var/folders/xy/T',7.9*g,{gain:null,checkedAt:null,growth:7.6*g,own:null,fresh:null}),
  item('st_d','Test-Apps im Simulator iPad','Simulator',6.1*g,{sign:'simulator',held:[{reason:'process_open',count:9,bytes:4*g,until:null,projects:[]}]}),
  item('st_e','Entwürfe','/Users/muster/Documents/entwuerfe',3.2*g,{silent:true})],
  more:2,bytes:77*g,gain:mine.gain+9.4*g,ready:2,checking:'st_c',later:0,checkedAt:now-600,stopping:false,approvals:[],unresolved:[]};
const base = {now,free:33.7*g,total:995*g,range:day,target:200*g,missing:166.3*g,actions:[],scanAt:now,rate:0,protection:{paths:[]},
  history:{from:now-day,to:now,points:Array.from({length:200},(_,i)=>{const free=(52-18.3*i/199+Math.sin(i/9))*g;return {at:now-day+i*day/199,free,low:free}}),incidents:[],marks:[],gaps:[]},
  freshness:{scanAt:now,pulseAge:4,scanSeconds:33,scanAge:4,scanComplete:true,fullDiskAccess:true,denied:0,blocked:[],skipped:[],accessChanged:[],events:true,measuring:true,archiveBytes:g}};
// Everything proven, nothing free yet: a task still works beside it.
const busy = JSON.parse(JSON.stringify(stacks));
Object.assign(busy,{unseen:12*g,gain:0,ready:0,later:mine.gain,state:'waiting',checking:null});
busy.items = [Object.assign(busy.items[0],{gain:0,units:0,possible:0,packageID:null,proofs:[],waits:mine.units,laterGain:mine.gain,
  held:[{reason:'session_active',count:mine.units,bytes:mine.gain,until:null,projects:['Nordlicht']},{reason:'no_proof',count:4,bytes:2.6*g,until:null,projects:[]}],
  options:busy.items[0].options.map(o=>({...o,gain:0,units:0,left:41.6*g,go:o.go.map(()=>0),goCount:o.go.map(()=>0),proof:o.go.map(()=>null),wait:o.go}))}),busy.items[3]];
// Only different packages. Nobody but the person can say what is still needed.
const single = JSON.parse(JSON.stringify(stacks));
const mixed = ['schnitt-a','rohfassung','probe-licht','export-final','schnitt-b','messung','entwurf-karte','rundgang','probe-ton'].map((name,i)=>({name,from:now-(30-i*3)*day,to:now-(30-i*3)*day,count:1,bytes:Math.round((1+((i*5)%9)*.8)*g)}));
Object.assign(single,{gain:0,ready:0,later:0,state:'waiting',checking:null});
single.items = [Object.assign(single.items[1],{id:'st_a',title:'Entwürfe von Fernglas',place:'/Users/muster/Documents/fernglas/entwuerfe',latest:'probe-ton',gain:0,held:[],waits:0,units:0,packageID:null,count:9,bytes:mixed.reduce((n,b)=>n+b.bytes,0),
  unit:'package',beyond:0,bars:mixed,options:[1,3,5].map(keep=>({keep,units:0,gain:0,possible:0,left:0,go:mixed.map(()=>0),goCount:mixed.map(()=>0),proof:mixed.map(()=>null),wait:mixed.map(()=>0),kept:mixed.map((_,i)=>i>=mixed.length-keep ? 1 : 0)})),
  picks:mixed.map((b,i)=>({path:'/Users/muster/Documents/fernglas/entwuerfe/'+b.name,name:b.name,at:Math.round(b.from),bytes:b.bytes,kept:i>5,proven:false,only:i>5?[]:['/Users/muster/Documents/fernglas/entwuerfe/'+b.name+'/karte.pck']})).sort((a,b)=>b.bytes-a.bytes)})];
const steps = JSON.parse(JSON.stringify(single));
steps.items = [Object.assign(steps.items[0],{title:'Zwischenstände von Codex in fernglas',place:'/Users/muster/Documents/fernglas',latest:null,sign:'checkpoint',count:0,bytes:6.4*g,own:6.4*g,
  steps:{id:'x',reason:'',count:41,mixed:3,uniqueCount:9,bytes:5.2*g,unique:[{path:'karte/entwurf.png',bytes:4e6},{path:'notizen/plan.md',bytes:12e3}],projects:[]}}),
  Object.assign(JSON.parse(JSON.stringify(stacks.items[3])),{id:'st_s'})];
// The folders of a person and the states Codex keeps of them, at the same place. Easy to mix up.
const pair = JSON.parse(JSON.stringify(single));
pair.items = [Object.assign(pair.items[0],{id:'st_f',title:'„Leuchtturm“ in Werkstatt',place:'/Users/muster/Documents/Werkstatt/Leuchtturm',
  worth:{own:7,names:['Ueberfahrt.mp4','Handwinde.mp4','stimme-3.wav'],partial:false,git:'no_commit',high:true,members:{[mixed[4] && '/Users/muster/Documents/fernglas/entwuerfe/schnitt-b']:4}}}),
  Object.assign(JSON.parse(JSON.stringify(steps.items[0])),{id:'st_g',title:'Zwischenstände von Codex in Leuchtturm',place:'/Users/muster/Documents/Werkstatt/Leuchtturm'})];
pair.items[1].steps.history = true;
const at = pair.items[0].picks.filter(p=>!p.kept).slice(0,2).map(p=>p.path).sort(), home = '/Users/muster/Documents/fernglas/entwuerfe/';
pair.items[0].worth.largest = [home+'schnitt-b/Ueberfahrt.mp4'];
const loss = {picks:at,count:1312,bytes:3.1*g,more:4,partial:false,failed:false,files:[
  {path:at[0]+'/Ueberfahrt.mp4',name:'Ueberfahrt.mp4',place:at[0].split('/').pop(),bytes:1.4*g,stays:false,look:true},
  {path:at[0]+'/ton/stimme-3.wav',name:'stimme-3.wav',place:at[0].split('/').pop()+'/ton',bytes:212e6,stays:true,look:true},
  {path:at[1]+'/Titelmusik.logicx',name:'Titelmusik.logicx',place:at[1].split('/').pop(),bytes:96e6,inside:41,look:true},
  {path:at[1]+'/Fernglas.app',name:'Fernglas.app',place:at[1].split('/').pop(),bytes:1.3*g,inside:1264,look:false},
  {path:at[1]+'/notizen.md',name:'notizen.md',place:at[1].split('/').pop(),bytes:12e3,look:true}]};
module.exports = {loss,pair,steps,busy,single,stacks,base,first,g,now};
