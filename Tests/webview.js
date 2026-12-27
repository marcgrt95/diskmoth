'use strict';

// Optional browser test. The bridge records messages but never calls Swift.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { chromium, webkit } = require('playwright');
const piles = require('./stacks.fixture.js').stacks;
const g = 1e9, now = 1797188400, first = now - 86400;
const inc = (minute, drop) => ({from:first + minute*60, to:first + (minute+30)*60, drop:drop*g, rate:drop*g/30});
const incidents = [inc(440,7.2), inc(1100,18.4), inc(1330,6.4)];
const points = Array.from({length:721}, (_,i) => {
  const at = first + i*120;
  const change = incidents.reduce((v,d) => v - d.drop * Math.max(0,Math.min(1,(at-d.from)/1800)),0);
  const wave = i === 720 || !i ? 0 : .62*Math.sin(i/23)+.24*Math.sin(i/5)+.19*Math.sin(i/2);
  const free = Math.round(g*(113.5 + wave + i/360) + change);
  return {at,free,low:free};
});
const data = [
  ['Nord','Testbuild',7.5,'Der Test ist abgeschlossen.','Der nächste Test braucht einen neuen Build.'],
  ['Sternwarte','Xcode',5.2,'Xcode baut dieses Projekt gerade.',''],
  ['Nord','Godot-Importcache',2.6,'Der Import ist abgeschlossen.','Godot importiert die Dateien erneut.']
].map(([project,label,size,reason,consequences],n) => ({
  project,label,reason,consequences,bytes:size*g,id:'test-'+n, path:'/Demo/'+project+'/'+label, allowed:n!==1
}));
const proposed = data.filter(x=>x.allowed);
const options = proposed.map(x=>({...x,privateBytes:x.bytes,measureID:x.id,bundleID:x.id,suggested:true}));
const bundles = proposed.map(x=>({...x,title:x.project+' · '+x.label,allocatedBytes:x.bytes,privateBytes:x.bytes,suggestedCount:1,suggestedBytes:x.bytes}));
const measures = proposed.map(x=>({...x,kind:'tmp',title:x.label,action:'delete',step:'Belege prüfen',how:[],evidence:[],verdict:'neu erzeugbar',
  members:[{path:x.path,bytes:x.bytes,verdict:'neu erzeugbar',reasons:[x.reason]}],estimate:{low:x.bytes,high:x.bytes,basis:'APFS'}}));
const rows = [['Nord',10.1],['Sternwarte',5.2]].map(([project,n])=>({project,delta:n*g,bytes:2*n*g,points:[{at:first,bytes:n*g},{at:now,bytes:2*n*g}],
  locations:[{path:'/Demo/'+project,bytes:2*n*g,delta:n*g,parts:{Builds:n*g}}],peak:{at:now,bytes:2*n*g},parts:[{name:'Builds',bytes:n*g}]}));
const base = {
  now,free:83.5*g,total:995*g,range:86400,target:200*g,missing:116.5*g,actions:[],scanAt:now,rate:0,protection:{paths:[]},
  history:{from:first,to:now,points,incidents,marks:[],gaps:[]},
  freshness:{scanAt:now,pulseAge:4,scanSeconds:33,scanAge:4,scanComplete:true,fullDiskAccess:true,denied:0,blocked:[],skipped:[],accessChanged:[],events:true,measuring:true,archiveBytes:g},
  projectWatch:{from:first,to:now,leaders:rows},projectReport:{from:first,to:now,rows,complete:true,scans:3,hours:24},projectLimit:20*g,projectHours:24,
  cleanup:{scanAt:now,evidenceAt:now,suggestedBytes:10.1*g,remaining:106.4*g,options,bundles},
  advice:{scanAt:now,at:now,measures,protected:[],plan:measures.map(x=>x.id),notes:[]}
};
const {from,to} = incidents[1];
const diagnosis = {from,to,scanFrom:from,scanTo:to,quality:'belastbar',lost:18.4*g,scanLost:18.4*g,growth:15.3*g,open:1.7*g,volumeGrowth:1.4*g,
  volumes:[{role:'VM',amount:1.4*g}],written:0,projects:rows.map(p=>({...p,amount:p.delta})),
  changes:data.map(x=>({path:x.path,amount:x.bytes,kind:'dir',insight:{typeName:x.label,step:'Belege prüfen',verdict:x.allowed?'Löschung prüfen':'Behalten',reason:x.reason,evidenceAt:now,measureID:x.id}}))};
const selection = [from,to];
function withGap(state) {
  return {...state,history:{...state.history, gaps:[[from,to]],
    points:points.filter(p=>p.at<=from||p.at>=to),
    gapDetails:[{from,to,freeChange:points.find(p=>p.at===to).free-points.find(p=>p.at===from).free,
      evidence:{reason:'sleep',sleepSeconds:1720}}],
    incidents:[{...incidents[1],gap:true}]}};
}
async function inspectGap(page,english) {
  const small=page.locator('.compass-spark');
  assert.equal(await small.locator('.gap-bridge').count(),1);
  const bridge=await small.locator('.gap-bridge').boundingBox();
  await page.mouse.move(bridge.x+bridge.width/2,bridge.y+bridge.height/2);
  const tip=page.locator('#tip');
  await tip.waitFor({state:'visible'});
  assert.match(await tip.innerText(),english?/asleep/:/Ruhezustand/);
  assert.match(await tip.innerText(),/30 min 0 s/);
  assert.match(await tip.innerText(),/−\d+[.,]?\d* GB/);
  await page.mouse.move(1,1);
  await tip.waitFor({state:'hidden'});
}
const state = {...base,selection,diagnosis,zoom:{from:from-900,to:to+900,points:points.filter(p=>p.at>=from-900&&p.at<=to+900),gaps:[]}};
const scan = {at:now,entries:data.map(x=>({...x,kind:'dir'})),denied:[],files:3,directories:3,vanished:0};
async function english(browser, name) {
  const errors = [];
  const page = await browser.newPage({viewport:{width:1180,height:800},colorScheme:'dark',reducedMotion:'reduce',timezoneId:'Europe/Berlin'});
  page.setDefaultTimeout(3000);
  page.on('pageerror',err=>{errors.push(err.message);console.error(err.message)});
  const dir = path.join(__dirname,'..','Resources');
  await page.route('**/*',route=>{
    const url = new URL(route.request().url()), file = url.pathname.slice(1);
    if(url.origin !== 'https://diskmoth.invalid' || !['index.html','style.css','panel.js'].includes(file))return route.abort();
    return route.fulfill({path:path.join(dir,file)});
  });
  await page.addInitScript(catalog=>window.diskMothEnglish = catalog, JSON.parse(fs.readFileSync(path.join(dir,'English.json'))));
  await page.goto('https://diskmoth.invalid/index.html');
  await page.evaluate(scan=>{
    window.sent = [];
    window.webkit = {messageHandlers:{storage:{postMessage:v=>window.sent.push(v)}}};
    window.storageScan(scan);
  },scan);
  const update = data=>page.evaluate(value=>window.storageUpdate(value,'off',''),data);

  const shot = async label=>{
    if(!process.env.DISKMOTH_SCREENSHOTS)return;
    const dest = path.resolve(__dirname,'../.build/ui');
    fs.mkdirSync(dest,{recursive:true});
    await page.mouse.move(1,1);
    await page.screenshot({path:path.join(dest,name+'-'+label+'.png')});
  };
  const nav = key=>page.click('aside [data-page="'+key+'"]');
  const unlimited = {...base,target:0,missing:null,recovery:{folders:10.1*g,merge:0,stacks:0,total:10.1*g}};

  const pathValue = '/Example/Prüfen/{0}/Ordner & <button>Keep</button>';
  const examples = JSON.parse(JSON.stringify(unlimited)
    .replaceAll('Der nächste Test braucht einen neuen Build.', 'The next test requires a new build.')
    .replaceAll('Der Test ist abgeschlossen.', 'Testing is complete.')
    .replaceAll('Belege prüfen', 'Check evidence')
    .replaceAll('Testbuild','Test build'));
  await update(withGap(examples));
  await inspectGap(page,true);
  await update(examples);
  assert.equal(await page.evaluate(()=>translateUI('Unbekannter Befehl „{0}“.','{0}')), 'Unknown command “{0}”.');
  assert.equal(await page.locator('html').getAttribute('lang'),'en');
  assert.equal(await page.innerText('#title'),'Clean Up');
  assert.match(await page.innerText('.compass-gain strong'),/10\.1\s*GB/);
  assert.equal(await page.evaluate(()=>translateUI('Folder {0}', '/Ordner/{0}')), 'Folder /Ordner/{0}');
  assert.equal(await page.evaluate(()=>translateUI('Abbrechen')), 'Cancel');
  for(const width of [1180,1024,760]){
    await page.setViewportSize({width,height:800});
    for(const key of ['history','stacks','projects','browse','system','measures']){
      await nav(key);
      const widthOK = await page.evaluate(()=>document.documentElement.scrollWidth <= innerWidth);
      assert(widthOK,key+' overflow at '+width);
      if (width===1180 && process.env.DISKMOTH_SCREENSHOTS) fs.writeFileSync(path.join(dir,'../.build/'+key+'.txt'),await page.innerText('body'));
    }
    await shot('english-'+width);
    await page.click('#theme');
  }
  await update({...state,diagnosis:{...diagnosis,changes:diagnosis.changes.map(c=>({...c,insight:{...c.insight,verdict:'Keep'},path:pathValue}))}});
  await nav('history');
  assert.equal(await page.locator('.path-detail').first().getAttribute('data-path'),pathValue);
  assert.equal(await page.locator('.path-detail .path').first().textContent(),pathValue);
  assert.equal(await page.locator('.path-detail .path button').count(),0);
  assert.equal(await page.locator('button').getByText('Keep',{exact:true}).count(),0);
  await page.click('#brief');
  const prompt = await page.inputValue('#brief-text');
  assert(prompt.includes('assistent --json'),prompt);
  assert(prompt.includes('loeschpruefung --json'),prompt);
  assert.deepEqual(errors,[]);
  await page.close();
  console.log(name, 'English OK');
}
async function run(browser, name) {
  const errors = [];
  const page = await browser.newPage({viewport:{width:1180,height:800},colorScheme:'dark',reducedMotion:'reduce',timezoneId:'Europe/Berlin'});
  page.setDefaultTimeout(3000);
  page.on('pageerror',err=>{errors.push(err.message);console.error(err.message)});
  const dir = path.join(__dirname,'..','Resources');
  await page.route('**/*',route=>{
    const url = new URL(route.request().url()), file = url.pathname.slice(1);
    if(url.origin !== 'https://diskmoth.invalid' || !['index.html','style.css','panel.js'].includes(file))return route.abort();
    return route.fulfill({path:path.join(dir,file)});
  });
  await page.goto('https://diskmoth.invalid/index.html');
  await page.evaluate(scan=>{
    window.sent = [];
    window.webkit = {messageHandlers:{storage:{postMessage:v=>window.sent.push(v)}}};
    window.storageScan(scan);
  },scan);
  const update = data=>page.evaluate(value=>window.storageUpdate(value,'off',''),data);
  const last = ()=>page.evaluate(()=>window.sent.at(-1));
  const shot = async label=>{
    if(!process.env.DISKMOTH_SCREENSHOTS)return;
    const dest = path.resolve(__dirname,'../.build/ui');
    fs.mkdirSync(dest,{recursive:true});
    await page.mouse.move(1,1);
    await page.screenshot({path:path.join(dest,name+'-'+label+'.png')});
  };
  const nav = key=>page.click('aside [data-page="'+key+'"]');
  const row = key=>page.locator('details.fold[data-managed="'+key+'"]');
  const isOpen = key=>row(key).evaluate(el=>el.open);
  // The way a person gets there: a click on the row.
  const unfold = async key=>{ if(!await isOpen(key))await row(key).locator(':scope>summary').click(); assert(await isOpen(key),key); };
  const unlimited = {...base,target:0,missing:null,recovery:{folders:10.1*g,merge:0,stacks:0,total:10.1*g}};
  await update(unlimited);
  assert.equal(await page.getAttribute('aside [aria-current=page]','data-page'),'measures');
  assert.match(await page.innerText('.compass-gain strong'),/10,1\s*GB/);
  assert.doesNotMatch(await page.innerText('#clear-head'),/200 GB|Ziel erreicht/);
  const sparkLabel = await page.locator('.compass-spark > span').boundingBox();
  const sparkChange = await page.locator('.compass-spark > b').boundingBox();
  assert(sparkLabel.x + sparkLabel.width <= sparkChange.x);
  await shot('start');
  await page.click('#theme');
  await shot('start-light');
  await page.click('#theme');
  await page.click('[data-action=edit-target]');
  assert(await page.locator('#target-dialog').isVisible());
  assert.equal(await page.locator('[data-action=reset-target]').isVisible(),false);
  await page.fill('#target-input','200');
  await page.keyboard.press('Enter');
  assert.deepEqual(await last(),{action:'target',value:200});
  await update(base);
  await page.click('[data-action=edit-target]');
  await page.click('[data-action=reset-target]');
  assert.deepEqual(await last(),{action:'target',value:0});
  await update(unlimited);
  await page.click('[data-action=next-source]');
  assert(await isOpen('folders'));
  assert.equal(await page.locator('.bundle [type=checkbox]:checked').count(),0);
  await row('folders').locator(':scope>summary').click();
  await nav('system');
  const folder = '/Demo/Team <Beta> & Partner';
  await update({...unlimited,projectFolders:[folder]});
  assert.equal(await page.locator('.workspace .path').innerText(),folder);
  await page.click('[data-action=workspace-remove]');
  assert.deepEqual(await last(),{action:'workspace-remove',value:folder});
  await update(base);
  await nav('measures');
  await update(withGap(base));
  await inspectGap(page,false);
  await update(base);
  await page.click('.compass-spark');
  assert.deepEqual(await last(),{action:'preview',value:selection});
  // Both pages start with every row closed.
  assert.equal(await page.locator('details.fold[open]').count(),0);
  await update(state);
  await shot('history');
  await page.click('#theme');
  assert.equal(await page.getAttribute('html','data-theme'),'light');
  await shot('light');
  await page.click('#theme');
  await page.click('#brief');
  assert.match(await page.inputValue('#brief-text'),/agent investigate/);
  await page.keyboard.press('Escape');
  assert.deepEqual(await last(),{action:'preview',value:selection});
  assert.equal(await page.locator('.path-detail').count(),3);
  await update({...state,advice:{...base.advice,scanAt:now-1,planHigh:5*g},cleanup:null});
  assert.match(await page.innerText('#goal-card'),/Aktuelle Belege fehlen/);
  assert.doesNotMatch(await page.innerText('#goal-card'),/Schätzung/);
  await update({...state,advice:{...base.advice,planLow:5*g,planHigh:5*g},cleanup:null});
  assert.match(await page.innerText('#goal-card'),/Schätzung/);
  assert.doesNotMatch(await page.innerText('#goal-card'),/keinen Vorschlag/);
  assert.equal(await page.locator('[data-action=locate]').count(),0);
  await update(state);
  assert.equal(await page.locator('[data-action=locate]').count(),2);
  await update({...state,advising:true});
  assert.match(await page.innerText('#goal-card'),/Belege werden geprüft/);
  assert.equal(await page.locator('[data-action=locate]').count(),0);
  await update({...state,advice:null,cleanup:null});
  assert.match(await page.innerText('#goal-card'),/Aktuelle Belege fehlen/);
  assert.equal(await page.locator('#goal-card [data-action=evidence]').count(),1);
  await update({...state,diagnosis:{...diagnosis,changes:diagnosis.changes.map(c=>({...c,path:c.path+'/child'}))}});
  assert.equal(await page.locator('[data-action=locate]').count(),0);
  await update(state);
  await page.locator('.path-detail summary').first().click();
  await page.click('[data-action=locate]');
  assert.equal(await page.locator('[data-cleanup]:checked').count(),0);
  await page.locator('[data-cleanup]').first().check();
  await page.click('#brief');
  const prompt = await page.inputValue('#brief-text');
  assert(prompt.includes(data[0].path)&&!prompt.includes(data[2].path));
  await page.click('[data-action=copy-brief]');
  assert.deepEqual(await last(),{action:'copyBrief',value:prompt});
  assert.equal(await page.textContent('#feedback'),'');
  await page.evaluate(()=>window.briefCopied(false));
  assert.equal(await page.textContent('#feedback'),'Kopieren fehlgeschlagen');
  await page.evaluate(()=>window.briefCopied(true));
  assert.equal(await page.textContent('#feedback'),'Prüfauftrag kopiert');
  await update({...state,advice:{...base.advice,at:now+1}});
  assert.equal(await page.locator('[data-cleanup]:checked').count(),0);
  await update(state);
  await nav('measures');
  const nested = {project:'demo',kind:'godot',ageDays:40,path:'/demo/nested/.godot/imported',state:'review',
    allocatedBytes:g,files:10,oldBytes30:g,reason:'inspect',
    trace:{origin:{client:'claude',task:'test',outcome:'succeeded',evidence:'verified',command:'swift test',relation:'exact'},
      signals:['changed','sampled'],writeSamples:[{app:'Codex',at:now-10}],firstSeen:now-50,previousAt:now-50,comparison:'changed',observations:2,deltaBytes:g}};
  const residues = {id:'sample',summary:{scanAt:now,evidenceAt:now,gitProgress:{pending:3,checked:8,unavailable:1}},labels:{godot:['Importe','Quelle prüfen']},
    messages:{inspect:'Prüfen',new:'Neu'},rows:[nested,{...nested,videos:{possibleTests:1,otherVideos:2,possibleTestBytes:g/8,otherVideoBytes:g/8},state:'protected',trace:null,path:'/demo/video'},{...nested,trace:null,path:'/demo/next',state:'recent',ageDays:1,reason:'new',oldBytes30:g/2}]};
  await update({...state,residues,residueKey:'sample'});
  assert.equal(await page.locator('.res-row').count(),1);
  await unfold('residue');
  await page.click('.res-row summary');
  assert.match(await page.innerText('.res-detail'),/nested/);
  assert.equal(await page.locator('.res-row [data-action]:not([data-action=reveal])').count(),0);
  assert.match(await page.innerText('.res-trace'),/swift test/);
  await page.selectOption('#residue-mode','sampled');
  assert.equal(await page.locator('.res-row').count(),1);
  assert.match(await page.innerText('.res-by'),/Zum Schreiben offen bei Codex/);
  await page.selectOption('#residue-mode','changed');
  assert.equal(await page.locator('.res-row').count(),1);
  assert.match(await page.innerText('.res-by'),/Claude/);
  await page.selectOption('#residue-mode','mixed');
  assert.equal(await page.locator('.res-row').count(),1);
  await page.click('.res-row summary');
  assert.match(await page.innerText('.res-detail'),/demo\/next/);
  await update({...state,residueKey:'sample'});
  assert.equal(await page.locator('.res-row').count(),1);
  await page.selectOption('#residue-mode','videos');
  assert.equal(await page.locator('.res-row').count(),1);
  await page.click('.res-row summary');
  assert.match(await page.innerText('.res-detail'),/Alle Videos bleiben geschützt/);
  assert.match(await page.innerText('.residue'),/8 geprüft · 3 offen · 1 ungeklärt/);
  await page.selectOption('#residue-mode','all');
  assert.equal(await page.locator('.res-row').count(),3);
  await page.selectOption('#residue-mode','7');
  for(const [width,height] of [[1440,900],[1180,800],[980,700],[760,520]]) {
    await page.setViewportSize({width,height});
    for(const key of ['history','stacks','projects','measures','browse','system']){
      await nav(key);
      const overflow = await page.evaluate(()=>document.documentElement.scrollWidth-window.innerWidth);
      assert(overflow<=1,key+' '+width+' overflow '+overflow);
      if(width===760||width===1180)await shot(key+width);
    }
  }
  await update(state);
  await nav('history');
  await page.click('[data-action=zoom]');
  assert.equal((await last()).action,'retainPreview');
  await page.click('[data-action=clear]');
  assert.deepEqual(await last(),{action:'select',value:null});
  const many = Array.from({length:8},(_,i)=>inc(100+i*60,6+i));
  await update({...base,selection:null,history:{...base.history,incidents:many}});
  assert.equal(await page.locator('.incident-card').count(),5);
  await page.click('[data-action=incidents-all]');
  assert.equal(await page.locator('.incident-card').count(),8);
  await page.click('[data-action=incidents-all]');
  assert.equal(await page.locator('.incident-card').count(),5);
  await update({...base,selection:null});
  await page.locator('.incident-card').first().click();
  assert.equal((await last()).action,'select');
  await page.click('#brief');await page.keyboard.press('Escape');
  await page.click('[data-action=edit-target]');
  await page.fill('#target-input','250');await page.keyboard.press('Enter');
  assert.equal((await last()).value,250);
  await update({...state,selection:[incidents[2].from,incidents[2].to],diagnosis:null});
  await page.click('[data-action=range][data-value="21600"]');
  assert.deepEqual(await last(),{action:'range',value:21600});
  await update({...base,range:21600,history:{...base.history,from:now-21600}});
  const box = await page.locator('#plot').boundingBox();
  await page.mouse.move(box.x+18,box.y+55);
  await page.mouse.down();
  await page.mouse.move(box.x+140,box.y+55,{steps:6});
  await page.mouse.up();
  const drag = await last();
  assert.equal(drag.action,'select');
  assert(drag.value[0] < drag.value[1] && drag.value[0] >= now-21600);
  await update({...base,selection:drag.value});
  await page.click('[data-action=clear]');
  await update({...base,history:{...base.history,points:[],incidents:[]}});
  assert.match(await page.textContent('#plot'),/nach den ersten Messungen/);
  assert.equal(await page.locator('#plot').getAttribute('data-scale'),null);
  await update(withGap(base));
  assert.equal(await page.locator('#plot .gap').count(),1);
  assert.equal(await page.locator('#plot .gap-bridge').count(),1);
  const bridge = await page.locator('#plot .gap-bridge').boundingBox();
  await page.mouse.move(bridge.x+bridge.width/2,bridge.y+bridge.height/2);
  await page.locator('#tip').waitFor({state:'visible'});
  assert.match(await page.innerText('#tip'),/Ruhezustand/);
  await page.focus('#gap-label');
  await page.keyboard.press('Enter');
  await page.locator('#gap-rows li').waitFor({state:'visible'});
  assert.match(await page.innerText('#gap-rows'),/30 min 0 s/);
  await shot('messluecken');
  await page.click('#gap-label');
  assert.equal(await page.locator('#plot .fall').count(),0);
  await nav('projects');
  await page.locator('.project-item').first().click();
  await page.click('#brief');
  assert.match(await page.inputValue('#brief-text'),/Nord/);
  await page.keyboard.press('Escape');
  await nav('browse');
  await page.fill('#query','Godot');
  assert.equal(await page.locator('#browse-results tbody tr').count(),1);
  await page.click('#scan');
  assert.equal((await last()).action,'scan');
  assert(!(await page.evaluate(()=>window.sent.some(m=>m.action==='delete'))));
  const tracks = [
    {id:'R',from,to,project:'Nord',client:'codex',state:'succeeded',task:'test <export>',root:'/Demo/Nord',
      paths:[data[0].path],peak:13*g,growth:7.5*g,parallel:true},
    {id:'IO',from:from+300,to,project:'Nord',client:'Claude',state:'observed',task:'Godot',root:'/Demo/Nord',paths:[],written:2*g},
    {id:'other',from:to+10,to:now,project:'Demo',client:'codex',state:'active',task:'other',root:'/Demo',paths:[]}
  ];
  const packages = proposed.map((x,i)=>({id:'s'+i,client:'codex',project:'Nord',task:'test',ended:to,outcome:'succeeded',
    outputs:[{id:'a'+i,candidateID:'k'+i,state:'candidate',kind:'test-export',path:x.path,privateBytes:x.bytes,purpose:'build'}]}));
  packages[0].outputs.push({id:'pending',state:'review',kind:'screenshot',path:'/Demo/<script>',preview:true,purpose:'visual'});
  const job = {project:'Nord',task:'export',variant:'debug',n:10,peak:9*g};
  packages[0].budget={start:{peak:9*g,availableForJob:4*g},observed:11*g,deviation:2*g,state:'above',alerts:['above_forecast']};
  const full = {...state,mission:{tracks},
    audit:{state:'partial',indexedBytes:4*g,indexedFiles:40,eligibleFiles:20,excluded:{git:{bytes:2*g,largeCount:1,largeBytes:g}},
      sessionStorage:{codex:{files:3,bytes:g,compressedBytes:g/2,compressedFiles:1,otherBytes:0,
        olderPlainBytes:g/2,olderPlainFiles:1,largeFiles:1,largest:[{minimumBytes:g/2,ageWeeks:5,compressed:false}]}},attributedFiles:5,unassignedBytes:g,newCodes:['gap'],
      findings:[{code:'gap',message:'Beleg fehlt.',count:2,example:'/test/<img>'+('a'.repeat(200)),largestBytes:g}]},
    learning:[{project:'<b>Projekt</b>',kind:'tmp',removed:1,removals:1,cancellations:2,absent:2,returned:1,unknown:0,retainedBytes:g}],
    inbox:{packages,keepBuilds:2,daily:{since:now,count:1,knownPrivateBytes:g,unknown:0,candidateIDs:['k0']}},reserve:{choices:[{...job,id:'choice'}],
    report:{planned:job,parallel:[job],headroom:15*g,availableForJob:6*g,
      reuse:[{path:'/test/<img>.app',at:now,next:'Eingaben prüfen'}],next:'wait_then_recheck',shortfall:3*g,projectedFree:197*g}}};
  await update(full);
  await nav('history');
  assert.equal(await page.locator('.track').count(),2);
  await page.click('#brief');
  assert.match(await page.inputValue('#brief-text'),/agent preflight/);
  assert.match(await page.inputValue('#brief-text'),/agent mission/);
  await page.keyboard.press('Escape');
  assert.equal(await page.textContent('#head-tasks strong'),'2');
  await unfold('tasks');
  await page.click('[data-action=track][data-value=R]');
  assert.match(await page.textContent('.track-info'),/Container/);
  assert.equal(await page.locator('.track export').count(),0);
  assert.match(await page.textContent('.passive'),/geschrieben/);
  assert.equal(await page.textContent('#head-reserve strong'),'6 GB');
  await unfold('reserve');
  await page.selectOption('#reserve-mode','300');
  assert.deepEqual(await last(),{action:'target',value:300});
  await page.selectOption('#reserve-job','choice');
  assert.deepEqual(await last(),{action:'planBuild',value:'choice'});
  assert.match(await page.textContent('.reserve'),/Warte, bis die anderen Aufgaben fertig sind/);
  await page.evaluate(()=>{window.modeNode=document.querySelector('#reserve-mode');document.querySelector('[data-action=track]').focus()});
  await update({...full,reserve:{...full.reserve,report:{...full.reserve.report,projectedFree:196*g}},
    mission:{tracks:tracks.map(t=>({...t,growth:8*g}))}});
  assert(await page.evaluate(()=>window.modeNode===document.querySelector('#reserve-mode') && document.activeElement.dataset.action==='track'));
  await page.locator('#reserve-mode').scrollIntoViewIfNeeded();
  await shot('reserve');
  for (const width of [760,980,1180,1440]) {
    await page.setViewportSize({width,height:820});
    for (const key of ['history','measures']) {
      await nav(key);
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1),key+' '+width);
      if(width===1180) await shot('mission-'+key);
    }
  }
  await unfold('quality');
  await page.click('[data-path=coverage] summary');
  await page.click('[data-path=learning] summary');
  assert.match(await page.locator('.audit-grid').first().innerText(),/25 %/);
  assert.match(await page.innerText('.gap'),/Neu seit/);
  assert.equal(await page.locator('.gap img').count(),0);
  await page.click('[data-path=sessionStorage] summary');
  assert.match(await page.innerText('[data-path=sessionStorage]'),/Mindestens 5 Wochen/);
  assert.match(await page.innerText('[data-path=sessionStorage]'),/Claude · keine Daten erfasst/);
  assert.match(await page.innerText('[data-path=coverage]'),/Git-Daten/);
  assert.match(await page.innerText('[data-path=learning] .lesson'),/<b>Projekt/);
  assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
  await unfold('inbox');
  await page.selectOption('#build-keep','3');
  assert.equal((await last()).action,'keepBuilds');
  await page.click('[data-action=packet-daily]');
  assert.match(await page.innerText('.run-budget'),/Über Prognose/);
  assert.match(await page.innerText('[data-action=packet-check]'),/^1 /);
  await page.click('[data-action=packet-clear]');
  await page.click('[data-action=packet-all]');
  await shot('inbox-open');
  await page.click('[data-action=previewOutput]');
  assert.deepEqual(await last(),{action:'previewOutput',value:'pending'});
  await page.click('[data-action=packet-check]');
  assert.deepEqual(await last(),{action:'inboxDelete',value:['k0','k1']});
  await page.click('[data-action=packet-all]');
  await update({...full,inbox:{packages:[]}});
  assert.equal(await page.locator('[data-action=packet-check]').count(),0);
  await update(full);
  assert.equal(await page.locator('[data-action=packet-check]').count(),0);
  const traces = {
    runs:[{id:'R_test',title:'Atlas',from:now-600,to:now,revision:4,subtitle:'Codex'}],
    incidents:[{id:'L_test',title:'30 GB',from:now-600,to:now,revision:1,subtitle:''}],
    selected:'L_test',revision:1,
    health:JSON.stringify({decision:{queued:20,expectedOutputs:7,acknowledged:18,exact:5,shared:1,noOutput:2,summary:'Zwei Meldungen offen.'},
      clients:[{client:'codex',missingSignals:['step_end'],pending:2,retries:1,acknowledged:18,received:20,failuresByCode:{}}],days:7}),
    detail:JSON.stringify({decision:{schema:1,subjectID:'L_test',from:now-600,to:now,lowAt:now-80,freeLossBytes:30*g,
      peakLossBytes:35*g,recoveryBytes:5*g,probeAtLow:false,pendingFreeLossBytes:2*g,pathInterval:{from:now-600,
      to:now-30,visibleDeltaBytes:22*g,otherDeltaBytes:3*g,residualBytes:3*g}},
      points:[{at:now-600,free:110*g},{at:now-585,free:105*g},{at:now-80,free:75*g},{at:now-65,free:78*g},{at:now,free:80*g}],
      items:[{path:'/test/Übung/'+('a'.repeat(140))+'<img>',from:now-600,to:now-30,relation:'firstObserved',runID:'R_test',afterBytes:4*g}]})
  };
  const report = {decision:{schema:1,subjectID:'R_test',windowFrom:now-600,windowTo:now,localDeltaBytes:4*g,
    peerDeltaBytes:6*g,sharedBytes:g,containerPeakBytes:12*g,rootQuality:'measured',containerQuality:'measured',attributionQuality:'shared',summary:'Die Ausgabe ist deklariert.'},
    lanes:[{label:'Atlas',from:now-600,to:now-200,bytes:4*g},{label:'Luna',from:now-450,to:now,bytes:6*g},
      {label:'Geteilt',from:now-450,to:now-200,bytes:g}],project:'Atlas',
    steps:[{task:'godot-export',variant:'macos-debug',from:now-600,to:now,coverage:'exact',relativePath:'builds/Spiel.app',deltaAllocatedBytes:4*g}]};
  for (const [width,height] of [[760,520],[1180,800]]) for (const colorScheme of ['light','dark']) {
    await page.setViewportSize({width,height});
    await page.emulateMedia({colorScheme});
    if (await page.getAttribute('html','data-theme')!==colorScheme) await page.click('#theme');
    assert.equal(await page.getAttribute('html','data-theme'),colorScheme);
    await nav('history');
    await update({...base,selection:null,traces});
    const pick = action=>page.locator('#sp-history [data-action="'+action+'"]').first();
    await unfold('trace');
    await page.click('[data-action=trace-route][data-value=incidents]');
    await page.click('.sp-pin');
    assert.match(await page.textContent('.sp-low'),/fehlt eine Pfadmessung/);
    await page.locator('#sp-history').scrollIntoViewIfNeeded();
    if(width===1180) await shot('loss-'+colorScheme);
    await pick('trace-agent').click();
    for(const mode of ['CLI','MCP','JSON']) {
      await page.click('[data-action=trace-mode][data-value='+mode+']');
      const code=await page.textContent('#trace-code');
      assert(code.includes('L_test') && !code.includes('/test/'));
      if(mode==='JSON') assert.deepEqual(JSON.parse(code),JSON.parse(traces.detail).decision);
    }
    await page.keyboard.press('Escape');
    assert.equal(await page.locator('#trace-dialog[open]').count(),0);
    await pick('trace-link').click();
    assert.deepEqual(await last(),{action:'trace',value:{id:'R_test',revision:4}});
    await update({...base,selection:null,traces:{...traces,selected:'R_test',revision:4,detail:JSON.stringify(report)}});
    assert.match(await page.textContent('.sp-events'),/Spiel.app/);
    await page.click('[data-action=trace-route][data-value=parallel]');
    assert.equal(await page.locator('.sp-lane').count(),3);
    await page.locator('#sp-history').scrollIntoViewIfNeeded();
    if(width===1180) await shot('parallel-'+colorScheme);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await nav('system');
    assert.match(await page.textContent('.sp-readout'),/90 %/);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));

    await nav('measures');
    const activate = key => page.click('[data-action="desk-tab"][data-value="'+key+'"]');
    const panel = async(operation,query,data,serial=operation)=>{
      await update({...base,...(operation==='preflight'?{free:218*g,missing:0}:{}),traces,decisions:{operation,serial,query:JSON.stringify(query),payload:JSON.stringify(data)}});
      assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1),operation+' '+width);
    };
    await activate('goals');
    const read={schema:1,subjectID:'z_demo',revision:4,state:'needs_review',mode:'gain',freeBytes:80*g,
      targetFreeBytes:110*g,baselineFreeBytes:80*g,missingNowBytes:30*g,netSinceStartBytes:0,needsReviewCount:2,reviewAllocatedBytes:3.2*g,coverage:"partial",
      checkedEstimateBytes:24.7*g,afterCheckedBytes:5.3*g,next:null};
    const goal={...read,decision:read,snapshot:'s_demo',checkedAt:now,items:[['Atlas · Godot-Importe',12],['Studio · Testexport',7.4],['Orbit · Prüflauf 34',5.3]].map(([label,n],i)=>({
      candidateId:'k_'+i,path:'/Demo/Projekte/'+label,privateBytes:n*g,evidence:['Quelle vorhanden · seit 12 Tagen unverändert']}))};
    const request={id:'z_demo',focus:'ready'};
    await panel('resolution',request,goal);
    assert.match(await page.textContent('.ds'),/5,3 GB noch zu finden/);
    await page.evaluate(()=>scrollTo(0,0));
    if(width===1180)await shot('ziel-'+colorScheme);
    await page.locator('[data-action=desk-pick]').last().click();
    assert.match(await page.textContent('.ds'),/10,6 GB noch zu finden/);
    await page.click('[data-action=desk-prepare]');
    assert.deepEqual((await last()).value.args.ids,['k_0','k_1']);
    await page.click('.ds [data-action=trace-agent]');
    assert.deepEqual(JSON.parse(await page.textContent('#trace-code')),read);
    await page.keyboard.press('Escape');
    await panel('resolution',request,{...goal,snapshot:null,decision:{...read,state:'waiting_scan'}},'stale');
    assert(await page.locator('[data-action=desk-prepare]').isDisabled());
    await activate('areas');
    await panel('areas',{focus:'all'},{total:3,decision:{subjectID:'areas'},items:[
      {areaID:'a_1',kind:'build',reason:'candidate',allocatedBytes:7.8*g},
      {areaID:'a_2',kind:'cache',reason:'in_use',allocatedBytes:3.1*g},
      {areaID:'a_3',kind:'Docker',reason:'nothing_recoverable',allocatedBytes:41*g,lastCheckedAt:now}]});
    await page.locator('[data-action=desk-row]').last().click();
    assert.match(await page.textContent('.ds'),/0 GB möglicher Gewinn/);
    if(width===1180)await shot('bereiche-'+colorScheme);
    await activate('reviews');
    await panel('reviews',{state:'pending'},{total:0,decision:{subjectID:'A_1'},items:[]},'pending');
    await page.click('[data-action=desk-filter][data-value="all"]');
    await panel('reviews',{state:'all'},{total:2,decision:{subjectID:'A_1'},items:[
      {project:'Atlas',purpose:'UI-Test',caseID:'A_1',path:'/demo/review/<img src=x>/Prüflauf',kind:'Testbilder',state:'pending',
        reason:'needs_review',origin:'registered',checkedAt:now,firstSeen:now-86400,lastSeen:now,allocatedBytes:null,partial:true,canReview:true,preview:true},
      {project:'Studio',purpose:'Export',caseID:'A_2',path:'/demo/review/Original.mov',kind:'Video',state:'blocked',
        reason:'contains_original',origin:'legacy',checkedAt:now,allocatedBytes:null,partial:true}]});
    assert.equal(await page.locator('.ds img').count(),0);
    if(width===1180)await shot('abnahme-'+colorScheme);
    await page.locator('[data-action=desk-row]').last().click();
    assert.equal(await page.locator('[data-action=desk-approve]').count(),0);
    await activate('receipt');
    await panel('receipt',{id:'demo'},{decision:{freeDeltaBytes:2.5*g,netFreeDeltaBytes:-2.35*g,returned:null,incidentIDs:['L_test']},
      readings:['before','after','first','short','five_minutes'].map((phase,i)=>({phase,at:now+[0,1,5,30,301][i],freeBytes:[82.5,85,85,85,80.15][i]*g})),
      items:[{kind:'cache',state:'removed',path:'/Demo/Studio/Cache'}]});
    await page.locator('[data-action=desk-point]').last().click();
    await page.evaluate(()=>scrollTo(0,0));
    if(width===1180)await shot('ergebnis-'+colorScheme);
    assert.equal(await page.locator('.ds circle').count(),5);
    assert.match(await page.textContent('.ds'),/80,15 GB/);
    assert.match(await page.textContent('.ds'),/2,35 GB seit Beginn/);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await nav('browse');
    const pv=async value=>page.locator('.pv [data-action="pv-tab"][data-value="'+value+'"]').click();
    await pv('providers');
    const providers=['Lightroom','Lokale KI','Codex und Claude','Chrome','Xcode und Godot','Paketmanager','Docker'].map((title,i)=>({
      providerID:i===0?'lightroom':'demo',title,subjectID:'app_'+i,detail:['Foto-Cache','Modelle','Sitzungen','HTTP-Cache','Testausgaben','uv und pnpm','Lokaler Dienst'][i],
      state:'available',observedAt:now,allocatedBytes:i?[0,6.4,2.8,1.6,3.1,4.2,41][i]*g:null,reclaimableBytes:i===6?0:null}));
    const light={...providers[0],basis:'user_report',appReportedBytes:0,limitBytes:15*g,actionID:'photo_1',
      guidance:'Der Cache ist leer. Die Obergrenze blieb unverändert.',steps:[{operation:'cache',state:'applied'},{operation:'limit',state:'unchanged',expectedBytes:5*g,afterBytes:15*g}]};
    await panel('providers',{},{decision:{subjectID:'providers'},items:providers});
    await page.locator('[data-action="pv-app"]').first().press('Enter');
    await panel('providers',{id:'app_0'},{decision:light,items:[light]},'light');
    assert.match(await page.textContent('.pv'),/Limit unverändert/);
    assert.match(await page.textContent('.pv'),/5 GB \/ 15 GB/);
    await page.evaluate(()=>scrollTo(0,0));if(width===1180)await shot('apps-'+colorScheme);
    await nav('projects');
    await pv('preflight');
    const forecast={subjectID:'demo',observedAt:now,state:'estimated',projectedFreeBytes:196*g,freeBytes:218*g,plannedPeakBytes:14*g,
      knownParallelBytes:8*g,goalMarginBytes:-4*g,targetFreeBytes:200*g,forecast:{model:'isolatedPeak',n:16,p90Bytes:14*g},reuse:{state:'verified_match',artifactID:'A_export_21'}};
    await panel('preflight',{session:'demo'},{knownDemand:22*g,decision:forecast,reuse:[{path:'/Orbit/review/r21/debug.app',next:'Nur für Darstellungstests.'}]});
    assert.match(await page.textContent('.pv'),/4 GB unter/);
    assert.equal(await page.locator('.pv-scale i').count(),1);
    await page.evaluate(()=>scrollTo(0,0));if(width===1180)await shot('build-'+colorScheme);
    await panel('preflight',{session:'demo'},{decision:{...forecast,projectedFreeBytes:null,goalMarginBytes:null,forecast:{n:9}}},'nine');
    assert.match(await page.textContent('.pv'),/Prognose offen/);
    await nav('measures');
    await activate('overview');
    const twins={state:'ready',bytes:6.4*g,count:38,waitingBytes:12.8*g,waitingCount:71,unresolved:0,comparedAt:now,comparing:false,
      groups:[{project:'Orbit',count:30,bytes:5.1*g},{project:'Atlas',count:8,bytes:1.3*g}],
      waiting:[{reason:'session_active',trigger:'session_end',count:70,bytes:12*g,projects:['Orbit','Nova'],until:null},{reason:'recent',trigger:'quiet_period',count:1,bytes:.8*g,projects:['Atlas'],until:now+600}]};
    // The clean-up page answers one question first. Folders may sit in two lists, so the values are never added up.
    await page.waitForTimeout(60); // pending toggle events of the last render
    await page.evaluate(()=>{openBundles.clear();foldShown.clear();delete signatures.page;});
    await update({...full,merge:twins,stacks:piles,simulators:{items:[{device:{udid:'SIM',name:'iPhone 18',runtime:'iOS 27',own:9*g,apps:[],changed:now},hold:null}],measuring:false,active:null,open:false,result:null}});
    assert.equal(await page.locator('details.fold[open]').count(),0);
    assert.match(await page.innerText('.compass-gain strong'),/36,4 GB/);
    assert.equal(await page.textContent('#head-folders strong'),'10,1 GB');
    assert.equal(await page.textContent('#head-merge strong'),'6,4 GB');
    assert.equal(await page.textContent('#stack-row strong'),'36,4 GB');
    assert.equal(await page.locator('.compass .hint').first().isVisible(),true);
    assert.equal(await page.innerText('#stack-link'),'');
    await page.evaluate(()=>scrollTo(0,0));
    await shot('aufraeumen-'+width+'-'+colorScheme);
    const recovery = {folders:10.1*g,merge:twins.bytes,stacks:piles.gain,total:10.1*g+twins.bytes+piles.gain,
      stackID:'st_a',largestStackBytes:piles.items[0].gain};
    await update({...unlimited,recovery,stacks:piles,merge:twins});
    assert.match(await page.innerText('.compass-next'),/Prüfläufe von Nordlicht/);
    assert.equal(await page.locator('#head-sims').isVisible(),false);
    assert.equal(await page.locator('#clear-head').getByText(/Ziel · 200 GB/).count(),0);
    assert.equal(await page.locator('.compass-spark').evaluate(el=>el.scrollWidth>el.clientWidth+1),false);
    assert.equal(await page.locator('.compass-next').evaluate(el=>el.scrollWidth>el.clientWidth+1),false);
    await shot('diskmoth-'+width+'-'+colorScheme);
    await page.evaluate(()=>scrollTo(0,document.body.scrollHeight));
    await shot('aufraeumen-unten-'+width+'-'+colorScheme);
    await page.evaluate(()=>scrollTo(0,0));
    await page.click('#stack-row [data-action=stackShow]');
    assert.equal(await page.textContent('#title'),'Stapel');
    await nav('measures');
    await update({...state,merge:twins});
    await unfold('folders');
    assert.equal(await page.locator('.bundle-open').first().isVisible(),true);
    await unfold('merge');
    assert.match(await page.innerText('#merge-card'),/6,4 GB geschätzt/);
    assert.match(await page.innerText('#merge-card'),/Orbit und Nova laufen noch/);
    // The list stays open between two visits of the page.
    if(!await page.locator('.merge-groups[open]').count())await page.click('.merge-groups summary');
    assert.match(await page.innerText('.merge-groups'),/Atlas · 8 Dateien/);
    await page.evaluate(()=>scrollTo(0,0));if(width===1180)await shot('zusammenlegen-'+colorScheme);
    // A new measurement keeps the list open and the page in place.
    await update({...state,merge:{...twins,bytes:6.3*g}});
    assert.equal(await page.locator('.merge-groups[open]').count(),1);
    assert(await isOpen('merge') && await isOpen('folders'));
    assert.equal(await page.textContent('#head-merge strong'),'6,3 GB');
    await page.click('[data-action=mergeTwins]');
    // Closed by hand it stays closed. A run that starts opens it once.
    await row('merge').locator(':scope>summary').click();
    assert(!await isOpen('merge'));
    assert.deepEqual(await last(),{action:'mergeTwins',value:''});
    await update({...state,advising:true,merge:{...twins,progress:{done:12,total:38,bytes:2.1*g,stopping:false}}});
    assert.equal(await page.getAttribute('.merge-bar','aria-valuenow'),'12');
    assert(await isOpen('merge'));
    assert.equal(await page.textContent('#head-merge strong'),'32 %');
    if(width===1180)await shot('fortschritt-'+colorScheme);
    await page.click('[data-action=stopMerge]');
    assert.deepEqual(await last(),{action:'stopMerge',value:''});
    await update({...state,merge:{...twins,state:'empty',bytes:0,count:0,groups:[],waiting:[],waitingBytes:0,unresolved:1,
      result:{count:36,skipped:2,unresolved:1,bytes:6.2*g,freed:6.1*g,cancelled:false,at:now}}});
    assert.match(await page.innerText('#merge-card'),/36 Dateien zusammengelegt · \+6,1 GB gemessen/);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await nav('history');
    await update({...state,merge:twins});
    assert.match(await page.innerText('#goal-card'),/Ohne Löschen\s*\+6,4 GB/);
    if(width===1180)await shot('ziel-'+colorScheme);
    // Start page: one line leads to the stacks.
    await update({...state,stacks:piles});
    assert.match(await page.innerText('#stack-line'),/36,4 GB kannst du jetzt löschen\. Die Pakete liegen in 2 Stapeln/);
    assert.match(await page.innerText('#goal-card'),/Stapel\s*\+36,4 GB/);
    // Warnings stay outside the rows. The gap to the goal is not said twice.
    await update({...state,stacks:piles,projectWatch:{from:first,to:now,leaders:[{...rows[0],alert:true}]},budgetWarnings:[
      {reason:'rapid_growth',message:'Der Platzverlust hat die Warnschwelle erreicht.',drop:5.8*g},{reason:'below_target',message:'Zum Speicherziel fehlen 101 GB.',drop:0}]});
    assert.match(await page.innerText('#budget-alert'),/Warnschwelle erreicht\. 5,8 GB/);
    assert.equal(await page.locator('#budget-alert p').count(),1);
    assert.match(await page.textContent('#reserve-body'),/fehlen 101 GB/);
    assert.equal(await page.locator('#head-reserve strong.warn').count(),1);
    assert.match(await page.innerText('#project-watch'),/Nord/);
    await shot('warnungen-'+width+'-'+colorScheme);
    await update({...state,stacks:piles});
    await page.evaluate(()=>{openBundles.clear();for(const d of document.querySelectorAll('details.fold'))d.open=false;scrollTo(0,0);});
    await shot('verlauf-'+width+'-'+colorScheme);
    await page.evaluate(()=>scrollTo(0,document.body.scrollHeight));
    await shot('verlauf-unten-'+width+'-'+colorScheme);
    await page.evaluate(()=>scrollTo(0,0));
    if(width===1180)await shot('stapel-start-'+colorScheme);
    await page.evaluate(()=>{stackOpen.clear();stackMore.clear();});
    await page.click('[data-action=stackShow]');
    assert.equal(await page.textContent('#title'),'Stapel');
    assert.match(await page.innerText('#piles'),/aus 2 von 6 Stapeln/);
    assert.equal(await page.textContent('#stack-badge'),'36,4 GB');
    assert.equal(await page.locator('.pile.open').count(),0,'Die Übersicht kommt zuerst');
    assert.deepEqual(await page.locator('.pile-group h3').allInnerTexts(),['Zum Löschen vorgeschlagen','Gerade nichts zu tun','Behältst du']);
    await shot('stapel-uebersicht-'+width+'-'+colorScheme);
    if(!await page.locator('.pile.open').count())await page.click('.pile-head');
    await page.focus('[data-pile]');
    await page.keyboard.press('End');
    assert.match(await page.innerText('.pile-word'),/lauf-0157 .* bleibt nach deiner Regel/);
    for(let i=0;i<4;i++)await page.keyboard.press('ArrowLeft');
    assert.match(await page.innerText('.pile-word'),/lauf-0153 .* löschbar/);
    // A new measurement leaves keyboard focus and column alone.
    await update({...state,stacks:{...piles,gain:36.1*g}});
    assert.equal(await page.evaluate(()=>document.activeElement.dataset.pile),'st_a');
    assert.match(await page.innerText('.pile-word'),/lauf-0153/);
    await update({...state,stacks:piles});
    // Drag the edge to the right: only the newest stays.
    await page.locator('.pile-edge').scrollIntoViewIfNeeded();
    const edge=await page.locator('.pile-edge').boundingBox(),area=await page.locator('.pile-time').boundingBox();
    await page.mouse.move(edge.x+1,area.y+70);await page.mouse.down();
    await page.mouse.move(area.x+area.width-4,area.y+70,{steps:6});
    assert.match(await page.innerText('.pile-word'),/Die neueste bleibt/);
    await page.mouse.up();
    assert.deepEqual(await last(),{action:'stackKeep',value:{id:'st_a',keep:1}});
    await update({...state,stacks:{...piles,gain:36*g}});
    await page.click('[data-action=stackKeep][data-keep="5"]');
    assert.deepEqual(await last(),{action:'stackKeep',value:{id:'st_a',keep:5}});
    await update({...state,stacks:piles});
    // No bridge response yet. The click itself must acknowledge the request exactly once.
    assert.deepEqual(await page.evaluate(()=>{
      const b=document.querySelector('[data-action=stackRun]'), before=window.sent.length;
      b.click(); b.click();
      return [b.disabled,b.textContent,b.getAttribute('aria-busy'),window.sent.length-before];
    }),[true,'Prüfung läuft …','true',1]);
    assert.match(await page.innerText('#feedback'),/bereitet den Dialog vor/);
    assert.deepEqual(await last(),{action:'stackRun',value:'st_a'});
    await update({...state,stacks:piles,stackPreparing:'st_a'});
    assert(await page.isDisabled('[data-action=stackRun]'));
    await update({...state,stacks:piles});
    await page.click('[data-action=stackLater]');
    assert.deepEqual(await last(),{action:'stackLater',value:'st_a'});
    await page.click('[data-action=stackPick]');
    assert.equal(await page.locator('[data-pile-pick]:disabled').count(),3);
    assert(await page.locator('[data-action=stackChosen]').isDisabled());
    await page.locator('[data-pile-pick]:not([disabled])').first().check();
    await page.waitForFunction(()=>window.sent.at(-1).action==='stackWeigh');
    assert.deepEqual((await last()).value,{id:'st_a',paths:['/Users/muster/Documents/nordlicht/pruefung/lauf-0154']});
    await page.click('[data-action=stackChosen]');
    assert.deepEqual(await last(),{action:'stackChosen',value:{id:'st_a',paths:['/Users/muster/Documents/nordlicht/pruefung/lauf-0154']}});
    await page.click('[data-action=stackPick]');
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await page.evaluate(()=>document.getElementById('piles').scrollIntoView());
    await shot('stapel-'+width+'-'+colorScheme);
    await update({...state,advising:true,stacks:{...piles,active:'st_a',progress:{phase:'removing',done:12,total:38,bytes:9*g}}});
    assert.equal(await page.getAttribute('#piles .merge-bar','aria-valuenow'),'12');
    const kinds=require('./stacks.fixture.js');
    await page.click('[data-action=stackStop]');
    assert.deepEqual(await last(),{action:'stackStop',value:''});
    // Everything waits for a task: the one big button decides now and deletes later.
    await update({...state,stacks:kinds.busy});
    if(!await page.locator('.pile-lead').count())await page.locator('.pile-head').first().click();
    await page.click('.pile-lead [data-action=stackLater]');
    assert.equal((await last()).action,'stackLater');
    assert.equal(await page.locator('[data-action=stackRun]').count(),0);
    await update({...state,stacks:kinds.steps});
    if(!await page.locator('[data-action=stackSteps]').count())await page.locator('.pile-head').first().click();
    await page.click('[data-action=stackSteps]');
    assert.equal((await last()).action,'stackSteps');
    assert.equal(await page.locator('#piles .danger').count(),0);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await shot('stapel-schritte-'+width+'-'+colorScheme);
    // Two cards of one project. The link and the retry lead to the right one, and its head is in view.
    await update({...state,stacks:{...kinds.pair,result:{title:'x',count:0,skipped:1,unresolved:0,bytes:0,freed:0,cancelled:false,at:now,reasons:{process_open:1},returned:true,steps:true,stackID:'st_g',programs:['Tonstudio']}}});
    if(!await page.locator('[data-stack=st_f] .pile-care').count())await page.click('[data-stack=st_f] .pile-head');
    assert.match(await page.innerText('[data-stack=st_f]'),/Diese Dateien könnten wichtig sein/);
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await page.evaluate(()=>document.querySelector('[data-stack=st_f]').scrollIntoView());
    await shot('stapel-wichtig-'+width+'-'+colorScheme);
    await page.click('[data-stack=st_f] [data-action=stackLook]');
    assert.deepEqual(await last(),{action:'stackLook',value:{id:'st_f'}});
    await page.click('[data-stack=st_f] [data-action=stackPick]');
    for(const p of kinds.loss.picks)await page.check('[data-pile-pick="'+p+'"]');
    await page.waitForFunction(n=>window.sent.at(-1).action==='stackWeigh'&&window.sent.at(-1).value.paths.length===n,kinds.loss.picks.length);
    assert.deepEqual((await last()).value.paths,kinds.loss.picks);
    const weighed=JSON.parse(JSON.stringify(kinds.pair)); weighed.items[0].loss=kinds.loss;
    await update({...state,stacks:weighed});
    await page.locator('.pile-loss [data-action=stackLook]').first().click();
    assert.deepEqual(await last(),{action:'stackLook',value:{id:'st_f',path:kinds.loss.files[0].path}});
    assert(await page.evaluate(()=>document.documentElement.scrollWidth<=window.innerWidth+1));
    await page.locator('.pile-loss').scrollIntoViewIfNeeded();
    await shot('stapel-verlust-'+width+'-'+colorScheme);
    await page.click('[data-stack=st_f] [data-action=stackPick]');
    await page.waitForFunction(()=>window.sent.at(-1).action==='stackWeigh'&&window.sent.at(-1).value.paths.length===0);
    await update({...state,stacks:{...kinds.pair,result:{title:'x',count:0,skipped:1,unresolved:0,bytes:0,freed:0,cancelled:false,at:now,reasons:{process_open:1},returned:true,steps:true,stackID:'st_g',programs:['Tonstudio']}}});
    await page.click('[data-action=stackGo]');
    assert.equal(await page.getAttribute('[data-stack=st_g] .pile-head','aria-expanded'),'true');
    assert(await page.evaluate(()=>{const r=document.querySelector('[data-stack=st_g]').getBoundingClientRect();return r.top>=-1&&r.top<window.innerHeight-60;}));
    assert.match(await page.innerText('[data-stack=st_g]'),/Zugriffe von Tonstudio/);
    await shot('stapel-verwechslung-'+width+'-'+colorScheme);
    await page.click('[data-stack=st_g] .pile-result [data-action=stackSteps]');
    assert.deepEqual(await last(),{action:'stackSteps',value:'st_g'});
    await page.click('[data-stack=st_f] .pile-head');
    // A suggestion shows on the start page. One click leads to the page and asks the app for its dialog.
    await nav('history');
    await update({...state,stacks:{...kinds.steps,wish:{stackID:'st_a',packageID:'st_a',source:'Claude',at:now}}});
    assert.equal(await page.textContent('#stack-badge'),'1');
    assert.match(await page.innerText('#stack-line'),/Claude schlägt vor, hier aufzuräumen/);
    // Fresh evidence does not lock the button. A click that has to wait says so.
    await update({...state,advising:true,stacks:{...kinds.steps,wish:{stackID:'st_a',packageID:'st_a',source:'Claude',at:now}}});
    assert(await page.isEnabled('[data-action=stackWish]'));
    await update({...state,scanning:true,stackWanted:'st_a',stacks:{...kinds.steps,wish:{stackID:'st_a',packageID:'st_a',source:'Claude',at:now}}});
    assert.match(await page.innerText('#stack-line'),/öffnet sich automatisch, sobald die Messung fertig ist/);
    await shot('stapel-wartet-'+width+'-'+colorScheme);
    await page.click('[data-action=stackUnwait]');
    assert.equal((await last()).action,'stackUnwait');
    await update({...state,stacks:{...kinds.steps,wish:{stackID:'st_a',packageID:'st_a',source:'Claude',at:now}}});
    await page.click('[data-action=stackWish]');
    assert.equal(await page.textContent('#title'),'Stapel');
    assert.deepEqual(await last(),{action:'stackSteps',value:'st_a'});
    assert.equal(await page.locator('.pile-approval [data-action=stackSteps]').count(),1);
    await shot('stapel-vorschlag-'+width+'-'+colorScheme);
    await nav('measures');
    assert.equal(await page.locator('#stack-link [data-action=stackWish]').count(),1);
    await update({...state,stacks:kinds.steps});
    assert.equal(await page.innerText('#stack-link'),'');
    assert.match(await page.innerText('#stack-row'),/Stapel öffnen/);
    await update(state);

    await activate('overview');
  }
  assert.deepEqual(errors,[]);
  console.log(name,'OK');
}
(async()=>{
  await Promise.all([[webkit,'webkit',process.env.DISKMOTH_WEBKIT],[chromium,'chromium',process.env.DISKMOTH_CHROME]].map(async([engine,name,exe])=>{
    const browser = await engine.launch(exe?{executablePath:exe}:{});
    try { await english(browser,name); await run(browser,name); } finally { await browser.close(); }
  }));
})().catch(err=>{console.error(err);process.exitCode=1});
