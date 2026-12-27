'use strict';

// Standalone WebKit/Chromium check with an isolated, synthetic native bridge.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {chromium,webkit} = require('playwright');
const dir = path.join(__dirname,'..','Resources');
const now = 1797188400, g=1e9, peak=now-300;
const base = {now,free:112*g,total:995*g,range:86400,target:0,actions:[],scanAt:now,rate:0,protection:{paths:[]},
  history:{from:now-86400,to:now,points:[{at:now-86400,free:150*g},{at:now,free:112*g}],incidents:[],marks:[],gaps:[]},
  freshness:{scanAt:now,pulseAge:4,scanSeconds:33,scanAge:4,scanComplete:true,fullDiskAccess:true,denied:0,blocked:[],skipped:[],accessChanged:[],events:true,measuring:true,archiveBytes:g}};
function sample(at,i) {
  const size=at===peak?96:18+7*Math.sin(i/3)+38*Math.sin(i/8)**6+17*Math.sin(i*2.7)**2;
  const name=at===peak?'Compiler <QA>':'Studio';
  const groups = Array.from({length:15},(_,j)=>{
    const rank = j%5, n=rank+1;
    const label=[name,'WebKit','Terminal','Finder','Preview'][rank];
    const project=['Nord','Demo','Cloud','Bild','Archiv'][rank];
    return {name:j<5?label:j<10?project:'Codex · '+project+' · '+(2400+j),kind:j<5?'app':j<10?'project':'session',
      process:rank===0?'swift-frontend':label,attribution:j<5?'direct':j===9?'ambiguous':j<10?'cwd':'session',count:6-rank,
      cpu:size/(2.4*n),ram:4*g/n,write:200e6*n,read:18e6*n,writtenBytes:6*g*n,
      observedSince:at-120*n,partial:rank===2};
  });
  return {at,ram:(18+size/16+1.4*Math.sin(i/12))*g,total:32*g,swap:Math.floor(i/17)*g/24,
    free:(119-i/120+.18*Math.sin(i/7))*g,cpu:size,pressure:at===peak?'warning':'normal',
    thermal:at===peak?'serious':'nominal',read:1.6*g,write:3*g,gpu:24,reason:at===peak?'memory':'normal',
    advice:at===peak?'wait':'go',duration:at===peak?129:0,swapDelta:at===peak?g/2:0,
    groups,processCount:374,unreadable:18,skippedDirectories:105,unassignedCPU:3.2,alerts:at===peak?[{kind:'idle',name:'Nord',process:'node',seconds:120}]:[]};
}
const samples = Array.from({length:700},(_,i)=>sample(now-(i<640?900+(640-i)*120:(699-i)*15),i))
  .filter(p=>p.at<=now-690||p.at>=now-570);
samples.find(p=>p.at===now-570).gap=true;
async function check(browser,engine,english) {
  const page = await browser.newPage({viewport:{width:1180,height:810},colorScheme:'light',timezoneId:'Europe/Berlin',reducedMotion:'reduce'});
  page.setDefaultTimeout(4000);
  const errors = [];
  page.on('pageerror',err=>{errors.push(err.message);console.error(err.message);});
  await page.route('**/*', route=>{
    const url=new URL(route.request().url()),file=url.pathname.slice(1);
    if(url.origin!=='https://demo.invalid'||!['index.html','style.css','panel.js'].includes(file))return route.abort();
    return route.fulfill({path:path.join(dir,file)});
  });
  if (english) await page.addInitScript(c=>window.diskMothEnglish=c,JSON.parse(fs.readFileSync(path.join(dir,'English.json'))));
  await page.goto('https://demo.invalid/index.html');
  await page.evaluate(()=>{
    window.sent=[];
    window.webkit={messageHandlers:{storage:{postMessage:value=>window.sent.push(value)}}};
  });
  const click=key=>page.click(key), text=key=>page.innerText(key);
  await page.evaluate(json=>{window.fixture=JSON.parse(json);},JSON.stringify(samples));
  const update=health=>page.evaluate(data=>{
    if (!data.health.samples) data.health.samples=window.fixture;
    window.storageUpdate(data,'off','');
  },{...base,health});
  const sent=()=>page.evaluate(()=>window.sent.at(-1));
  const shot=async label=>{
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth),false,label);
    assert.doesNotMatch(await text('main'),/undefined|NaN|__\w+/);
    if (!process.env.HEALTH_SCREENSHOTS) return;
    const dest=path.join(__dirname,'..','.build','ui50');
    fs.mkdirSync(dest,{recursive:true});
    await page.mouse.move(1,1);
    await page.screenshot({path:path.join(dest,engine+(english?'-en-':'-de-')+label+'.png')});
  };
  const send=panel=>page.evaluate(data=>window.storageLoad(data),panel);
  // A load-only update may precede the first scan. Later scans preserve it.
  await send({samples:[samples.at(-1)],order:[now]});
  await page.evaluate(data=>window.storageUpdate(data,'off',''),base);
  assert.match(await text('.pulse-link'),/CPU/);
  await send({samples:[{...samples.at(-1),cpu:47}],order:[now]});
  assert.match(await text('.pulse-link'),/47 %/);
  await shot('home');
  await click('.pulse-link');
  assert.deepEqual(await sent(),{action:'healthView',value:true});
  await update({samples:[]});
  assert.equal(await page.isVisible('#pulse-empty'),true);
  assert.equal(await page.isDisabled('#brief'),true);
  await update({});
  await shot('latest');
  assert.match(await text('#pulse-ram-share'),/%/);
  assert.match(await text('.pulse-leader'),/Studio/);
  assert.match(await text('.pulse-coverage'),/105.*3[,.]2 %/s);
  assert.match(await text('.pulse-written'),/6 GB.*58:00/);
  assert.ok(await page.getAttribute('.pulse-written','title'));
  assert.ok(await page.getAttribute('.pulse-partial','aria-label'));
  assert.equal(await page.locator('.pulse-hole').count(),1);
  assert.match(await text('#pulse-groups'),/Studio/);
  const plot=page.locator('#pulse-chart'), box=await plot.boundingBox();
  const pick=ratio=>page.mouse.click(box.x+box.width*ratio,box.y+box.height/2);
  await pick(.3);
  assert.equal(await page.isVisible('#pulse-reset'),false);
  await pick(2/3);
  assert.match(await text('#pulse-groups'),/Compiler <QA>/);
  assert.equal(await page.locator('qa').count(),0);
  await plot.press('ArrowLeft');
  assert.doesNotMatch(await text('#pulse-groups'),/Compiler/);
  await plot.press('ArrowRight');
  await plot.press('Escape');
  await click('#peak-cpu');
  await shot('peak');
  assert.match(await text('.pulse-leader'),/RAM.*Compiler/s);
  assert.equal(await page.getAttribute('#pulse-groups th:nth-child(3)','aria-sort'),'descending');
  await send({samples:[sample(now+15,701)],order:[now,now+15]});
  assert.match(await text('#pulse-groups'),/Compiler/);
  assert.match(await page.evaluate(()=>brief()),new RegExp('~/Applications/DiskMoth.app/Contents/MacOS/DiskMoth agent health --at '+peak+' --json'));
  await click('#pulse-reset');
  assert.doesNotMatch(await text('#pulse-groups'),/Compiler/);
  assert.equal(await plot.getAttribute('aria-valuemax'),'1');
  await plot.press('Home');
  assert.match(await text('#pulse-time'),/00:00|00:00 PM/);
  await plot.press('Escape');
  await send({samples:[],order:[now+15],menu:true});
  assert.equal(await page.isChecked('#pulse-menu'),true);
  assert.equal(await plot.getAttribute('aria-valuemax'),'0');
  await update({});
  await click('#health-kind-project');
  assert.ok(await page.getAttribute('.pulse-uncertain','title'));
  await click('#sort-write');
  await page.locator('#pulse-groups').scrollIntoViewIfNeeded();
  await shot('groups');
  await page.evaluate(()=>window.scrollTo(0,0));
  assert.match(await text('#pulse-groups tbody tr:first-child'),/Archiv/);
  await click('#health-kind-session');
  assert.match(await text('#pulse-groups'),/Codex/);
  await click('#health-range-86400');
  await click('#theme');
  await shot('day');
  await page.setViewportSize({width:760,height:520});
  await shot('small');
  await click('#health-range-3600');
  await click('#peak-cpu');
  await shot('small-peak');
  await click('#pulse-reset');
  const first={at:now-5,reason:'warming',ram:22*g,total:32*g,pressure:'normal',free:115*g,swap:5*g};
  await send({samples:[first],order:[first.at]});
  await shot('first');
  assert.equal(await plot.getAttribute('aria-valuemax'),'0');
  assert.equal(await text('#value-cpu'),'–');
  const next={...samples.at(-1),reason:'cpu',duration:70,advice:'wait',cpu:99,
    groups:[{kind:'app',name:'Compiler <QA>',count:163,process:'swift-frontend',cpu:88,ram:24*g}]};
  await send({samples:[next],order:[first.at,next.at]});
  await shot('pair');
  assert.match(await text('.pulse-leader'),/Compiler <QA>.*163/s);
  await plot.press('Home');
  assert.equal(await text('#value-cpu'),'–');
  await plot.press('End');
  assert.equal(await text('#value-cpu'),'99 %');
  await plot.press('Escape');
  for (const reason of ['gpu','thermal']) {
    await update({samples:[{...next,reason}]});
    assert.equal(await page.locator('.pulse-leader').count(),0);
    assert.doesNotMatch(await text('#pulse-stats'),/Compiler/);
  }
  await update({samples:[{at:now,reason:'warming'}],saveFailed:true,stale:true});
  assert.equal(await text('#value-ram'),'–');
  await shot('stale');
  await click('#pulse-menu');
  assert.deepEqual(await sent(),{action:'healthMenu',value:true});
  await click('aside [data-page="measures"]');
  assert.deepEqual(await sent(),{action:'healthView',value:false});
  await page.evaluate(()=>window.storageHealth());
  assert.equal(await text('#title'),english?'System load':'Auslastung');
  assert.deepEqual(errors,[]);
  await page.close();
  console.log(engine,english?'en':'de','OK');
}
(async()=>{
  for (const [engine,name,exe] of [[webkit,'webkit',process.env.DISKMOTH_WEBKIT],[chromium,'chromium',process.env.DISKMOTH_CHROME]]) {
    if (process.argv[2] && process.argv[2]!==name) continue;
    const browser=await engine.launch(exe?{executablePath:exe}:{});
    try {
      if (process.argv[3]!=='en') await check(browser,name,false);
      if (process.argv[3]!=='de') await check(browser,name,true);
    } finally { await browser.close(); }
  }
})().catch(err=>{console.error(err); process.exitCode=1;});
