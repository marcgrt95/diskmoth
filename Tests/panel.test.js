'use strict';

// Prüft die Darstellung: Die Seite rechnet nicht selbst, sie zeigt die Auswertung der App.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const nodes = {};
const listeners = {};
const messages = [];
const element = id => (nodes[id] ??= { id, dataset: {}, style: {}, innerHTML: '', textContent: '', hidden: false,
  setCustomValidity(message) { this.error = message; }, reportValidity() {}, setAttribute() {}, removeAttribute() {}, addEventListener() {}, clientWidth: 900, clientHeight: 250 });
const context = vm.createContext({
  crypto: require('node:crypto').webcrypto,
  Intl, Date, Map, Set, Number, Math, JSON, Object, String, assert, listeners, messages, performance: { now: () => 0 },
  window: { webkit: { messageHandlers: { storage: { postMessage: value => messages.push(value) } } }, addEventListener() {}, scrollTo() {}, innerWidth: 1200 },
  document: { addEventListener(type, cb) { listeners[type] = cb; }, getElementById: id => (id === 'plot' && !nodes.content?.innerHTML ? null : element(id)), querySelectorAll: () => [] },
});
vm.runInContext(fs.readFileSync(new URL('../Resources/panel.js', 'file://' + __filename), 'utf8'), context);
vm.runInContext(`
  assert.equal(view, 'measures');
  {
    // Each cursor, label and group belongs to an actual observation.
    const first={at:100,ram:10e9,free:12e9,cpu:null,swap:0};
    const high={at:105,ram:11e9,free:8e9,cpu:96,swap:0};
    const after={at:180,gap:true,free:9e9,ram:null,cpu:0,swap:0};
    const curve=healthSeries([first,high,after],900);
    assert.equal(curve.lanes[0].peak,high);
    assert.equal(curve.lanes[3].peak,high);
    assert.equal(curve.lanes[0].stroke.split('M').length,3);
    assert.equal(curve.gaps[0][0],high);
    assert.equal(curve.gaps[0][1],after);
    const tracked=taskTracking({activity:'idle',capture:'joined_mid_task',steps:5,completed:3,open:2,lastToolAt:100});
    assert(tracked.includes(trackingCopy.idle) && tracked.includes(trackingCopy.gap) && tracked.includes('3'));
    assert(taskTracking({activity:'heartbeat_only',capture:'heartbeat_only'}).includes(trackingCopy.legacy));
    assert(!taskTracking({activity:'uncertain',capture:'heartbeat_only'}).includes(trackingCopy.recent));
    const delivery=hookWindow({days:7,sinceUpdate:{since:100,clients:[{client:'codex',state:'silent',received:0,acknowledged:0,errors:0,pending:0,withoutSteps:2}]}});
    assert(delivery.includes(trackingCopy.silent) && !delivery.includes('undefined'));
    const hookStatus=overrides=>hookWindow({sinceUpdate:{since:100,clients:[{client:'claude',
      state:'partial',received:4,acknowledged:4,errors:0,pending:0,partial:1,baselineMissing:1,allPhases:true,...overrides}]}});
    assert(hookStatus({}).includes(trackingCopy.baseline));
    assert(hookStatus({}).includes(trackingCopy.partial));
    assert(!hookStatus({state:'failing'}).includes(trackingCopy.baseline));
    assert(hookStatus({state:'ok',received:undefined}).includes(trackingCopy.unknown));
    assert(hookStatus({state:undefined}).includes(trackingCopy.unknown));
    assert(!hookStatus({state:'<img>',client:'<img>'}).includes('<img>'));
    assert(hookWindow({sinceUpdate:{state:'unknown'}}).includes(trackingCopy.unknown));
    assert(hookStatus({partial:2}).includes(trackingCopy.partial));
    assert(hookStatus({allPhases:false}).includes(trackingCopy.partial));
    assert(hookStatus({state:'failing'}).includes(trackingCopy.failing));
    assert.equal(healthValue('cpu',null),'–');
    assert.equal(healthValue('cpu',0),'0 %');
    assert.equal(healthValue('write',0),'0 Byte/s');
    assert(!/NaN|undefined|Infinity/.test(healthPlots(healthSeries([first],900))));
    const row={kind:'app',name:'<test>',attribution:'ambiguous',cpu:5,ram:11e9,process:'<process>'};
    const busy={reason:'memory',advice:'wait',cpu:96,groups:[row,{...row,name:'Demo',cpu:90,ram:2e9}]};
    assert(healthLeader(busy).includes('&lt;test&gt;'));
    assert(healthTable(busy).includes(healthWords.attr_ambiguous));
    assert(!healthTable(busy).includes('<process>'));
    assert(healthFlags([{kind:'restart',name:'<test>',process:'<process>'}]).includes('&lt;process&gt;'));
    assert(healthStats(busy).includes(healthWords.advice_wait));
    assert(!healthStats({...busy,reason:'gpu'}).includes('&lt;test&gt;'));
    assert(healthStats({...busy,reason:'gpu'}).includes(healthWords.gpuOnly));
    assert(healthStats({...busy,reason:'thermal'}).includes(healthWords.thermalOnly));
    assert(healthStats({...busy,reason:'busy',advice:'watch'}).includes(healthWords.advice_watch));
    assert.equal(healthWritten({writtenBytes:0},105),'');
    assert.equal(healthWritten({observedSince:106,writtenBytes:0},105),'');
    assert(healthWritten({observedSince:103,writtenBytes:0},105).includes('0 Byte'));
    assert(healthWritten({observedSince:103,writtenBytes:2e9},105).includes(healthWords.observed));
    assert(healthWarning({...row,partial:true}).includes(healthWords.partial));
    const coverage=healthTable({groups:[],skippedDirectories:3,unassignedCPU:0});
    assert(coverage.includes(healthWords.unassigned) && coverage.includes('0 %') && coverage.includes(healthWords.skippedDirectories));
    healthUI.pinned=busy;
    assert(!healthStats(busy).includes(healthWords.advice_wait));
    healthUI.pinned=null;
  }
  assert.equal(messages.length, 0);
  assert(clearHead().includes('data-action="scan"') && !clearHead().includes('NaN'));
  {
    // First launch, then a completed scan on a Mac with no project history.
    const fresh={target:0,actions:[],scanning:true,range:86400,projectFolders:[],recovery:{},
      freshness:{scans:0,measuring:true,events:true,scanComplete:false,blocked:[],denied:0,accessChanged:[]}};
    window.storageUpdate(fresh,'off','');
    assert(byId('sources').hidden && clearHead().includes('DiskMoth misst noch'));
    assert.equal(compassSpark(),'');
    assert(!systemPage().includes('DiskMoth konnte die APFS-Volumes nicht abfragen.'));
    assert(systemPage().includes('Scans · 0'));
    for (const [access, color, label] of [[undefined, '', 'nicht geprüft'], [false, 'bad', 'fehlt'], [true, 'ok', 'aktiv']]) {
      board.freshness.fullDiskAccess = access;
      assert(systemPage().includes('Festplattenvollzugriff</span><strong class="' + color + '">' + label + '</strong>'));
    }
    assert(projectsPage().includes('class="primary" data-action="workspace-add"'));
    const quiet={...fresh,scanAt:10,scanning:false,free:17e9,total:256e9,
      freshness:{scanAt:10,scanComplete:true,pulseAge:1},
      history:{points:[],incidents:[],gaps:[]},projectReport:{to:10,rows:[]},
      advice:{scanAt:10,at:12,measures:[],protected:[],plan:[],notes:[]},
      cleanup:{scanAt:10,evidenceAt:12,options:[],bundles:[]},recovery:{folders:0,total:0},
      merge:{state:'empty',bytes:0},inbox:{packages:[],keepBuilds:2}};
    window.storageUpdate(quiet,'off','');
    assert(byId('sources').hidden && clearHead().includes('Dateien ansehen'));
    assert(!systemPage().includes('Scans ·'));
    assert(!/data-managed="(inbox|kept|residue)"/.test(measuresPage()));
    assert(projectsPage().includes('class="primary" data-action="workspace-add"'));
    for (const html of [projectsPage(),systemPage(),clearHead(),goalCard(),planPanel(),measuresPage(),brief()]) {
      assert(!/undefined|NaN|200 GB|Ziel erreicht|Ziel 0 Byte/.test(html));
    }
    assert.equal(messages.length,0);
  }
  const g = 1e9, evil = '/private/tmp/" onclick="alert(1)';
  const change = { path: evil, amount: 3*g, bytes: 3*g, before: 0, kind: 'dir', group: 'x', approx: true, gone: false, source: 'probe', seenAt: 100,
    insight: { typeName: '<Projektdatei>', verdict: 'sichten', reason: 'Gehört zum Archiv.', step: 'Kopie prüfen.', evidenceAt: 600 },
    links: [{ process: 'node', confidence: 'hoch', basis: 'Hatte <x> geöffnet', written: 2*g }] };
  board = { range: 86400, free: 115*g, total: 995*g, target: 200*g, missing: 85*g, rate: -300*1048576, actions: [], selection: [100, 700],
    history: { from: 0, to: 86400, points: [{ at: 10, free: 130*g, low: 130*g }, { at: 700, free: 115*g, low: 115*g }], gaps: [], marks: [],
      incidents: [{ id: '100-700', from: 100, to: 700, before: 130*g, low: 115*g, drop: 15*g, rate: g, gap: false, ongoing: false }] },
    diagnosis: { from: 100, to: 700, freeBefore: 130*g, freeAfter: 115*g, lost: 15*g, scanFrom: 50, scanTo: 800, scanLost: 15*g, growth: 3*g,
      volumes: [{ name: 'VM', role: 'VM', amount: 10*g }], volumeGrowth: 10*g, open: 2*g, changes: [change], shrunk: [], processes: [], written: 0,
      coverage: [{ path: '/Users/x/Library/Application Support/MobileSync', change: 'lesbar', bytes: 193*g }], notes: ['Grenze'], quality: 'eingeschränkt', gapSeconds: 0, probes: 1 } };
  assert.ok(!changeRow({...change, approx:false, before:0}, 3*g).includes('Erstmals im Vergleich erfasst'));
  assert.equal(duration(5), '5 Sekunden');
  assert.equal(duration(60), '1 Minute');
  assert.ok(span(100, 105).includes(':45'));
  const html = diagnosisPanel();
  assert.ok(html.includes('15 GB weniger frei'));
  assert.ok(html.includes('erstmals lesbar, kein Zuwachs'));
  assert.ok(html.includes('Zuordnung hoch') && html.includes('Nachmessung'));
  assert.ok(html.includes('+10 GB Swap') && html.includes('+2 GB ungeklärt'));
  assert.ok(!html.includes('" onclick="') && !html.includes('<x>'));
  assert.ok(freeCard().includes('fällt um'));

  assert.ok(html.includes('Erstmals im Vergleich erfasst') && html.includes('nur geschätzt'));
  assert.ok(html.includes('&lt;Projektdatei&gt;') && html.includes('Gehört zum Archiv.') && html.includes('Kopie prüfen.') && html.includes('Geprüft am'));
  assert.ok(!html.includes('<Projektdatei>') && html.includes('unterschiedliche Zeiträume'));
  assert.ok(html.includes('Aufteilung des Platzverlusts zwischen den Vollscans'));
  const source = changeRow({...change,insight:{...change.insight,reportedBy:'codex',purpose:'<qa>',reviewState:'pending'}},g);
  assert.ok(source.includes('codex') && source.includes('Abnahme offen') && !source.includes('<qa>'));
  const historical = changeRow({ ...change, insight: undefined }, g * 3);
  assert.ok(historical.includes('Für diesen Pfad fehlen Belege') && historical.includes('Prüfe den Inhalt'));
  const comparison = board.diagnosis;
  board.diagnosis = {...comparison, open:-2*g};
  assert.ok(diagnosisPanel().includes('−2 GB Gegenbewegung'));
  board.diagnosis = comparison;
  for (const [lost, scanLost, heading, scanHeading] of [
    [-434e6, -209e6, '434 MB mehr frei', '209 MB mehr frei'],
    [-434e6, 209e6, '434 MB mehr frei', '209 MB weniger frei'],
    [0, 0, 'Freier Platz unverändert (0 Byte)', 'Freier Platz unverändert (0 Byte)'],
    [undefined, null, 'Änderung des freien Platzes unbekannt', 'Änderung des freien Platzes unbekannt'],
  ]) {
    board.diagnosis = { ...comparison, lost, scanLost };
    const h = diagnosisPanel();
    assert.ok(h.includes(heading) && h.includes(scanHeading) && !h.includes('class="stack"'));
  }
  board.diagnosis = { ...comparison, open: -g };
  assert.ok(!diagnosisPanel().includes('class="stack"') && diagnosisPanel().includes('−1 GB Gegenbewegung'));
  board.diagnosis = comparison;

  const member = (path, verdict) => ({ path, bytes: g, verdict, reasons: verdict === 'geschützt' ? ['node (PID 1) hat dort sein Arbeitsverzeichnis'] : [] });
  const measure = { id: 'tmp:cr', kind: 'tmp', title: 'Prüfordner', verdict: 'neu erzeugbar', bytes: g, protectedBytes: g, action: 'delete',
    estimate: { low: 0.2*g, high: g, open: true, basis: 'Klone' }, reason: 'r', evidence: [], step: 's', how: ['h'], consequences: 'c',
    members: [member('/private/tmp/cr-a', 'neu erzeugbar'), member('/private/tmp/cr-b', 'geschützt')], expected: g };
  board.advice = { at: 1, scanAt: 1, target: 200*g, free: 115*g, missing: 85*g, measures: [measure], protected: [], plan: ['tmp:cr'], planLow: 0, planHigh: g, notes: [] };
  const backed = { ...change, insight: { ...change.insight, evidenceAt: 1, measureID: measure.id } };
  assert.ok(pathInsight(backed).includes('data-action="open-measure"'));
  assert.ok(!pathInsight({ ...backed, insight: { ...backed.insight, evidenceAt: 0 } }).includes('data-action="open-measure"'));
  assert.ok(!pathInsight({ ...backed, insight: { ...backed.insight, measureID: 'unbekannt' } }).includes('data-action="open-measure"'));
  board.scanAt = 1;
  const syncOptions = () => {
    board.cleanup = {scanAt:1,evidenceAt:1,options:measure.members.map(m => ({path:m.path, measureID:measure.id}))};
  };
  syncOptions();
  const card = measureCard(measure, 1);
  assert.equal((card.match(/data-check=/g) || []).length, 1);
  assert.ok(!card.includes(' checked') && card.includes('disabled>Ausgewählte Ordner löschen'));
  assert.ok(card.includes('Alle wählbaren Ordner auswählen (1)') && card.includes('offen, höchstens 1 GB'));
  measure.members.push(...Array.from({ length: 41 }, (_, i) => member('/tmp/m-' + i, 'neu erzeugbar')));
  assert.equal((memberRows(measure).match(/data-check=/g) || []).length, 1);
  syncOptions();
  assert.equal((memberRows(measure).match(/data-check=/g) || []).length, 42);
  const buttons = { contains: () => false };
  const measureNode = { dataset: { measure: measure.id }, querySelector: () => buttons, querySelectorAll: () => [] };
  const click = action => listeners.click({ target: { closest: () => ({
    dataset: { action, value: measure.id }, closest: () => measureNode
  }) } });
  click('delete');
  assert.equal(messages.length, 0);
  click('select-members');
  assert.equal(selectedPaths.size, 42);
  assert.ok(!selectedPaths.has('/private/tmp/cr-b') && buttons.innerHTML.includes('Auswahl aufheben'));
  click('select-members');
  assert.equal(selectedPaths.size, 0);
  listeners.change({ target: { dataset: { check: '/tmp/m-40' }, checked: true, closest: () => measureNode } });
  click('delete');
  assert.deepEqual(messages.pop().value.paths, ['/tmp/m-40']);
  assert.equal(selectedPaths.size, 0);
  measure.members.push(...Array.from({ length: 59 }, (_,i) => member('/tmp/extra-'+i, 'neu erzeugbar')));
  syncOptions();
  click('select-members');
  assert.equal(selectedPaths.size,101);
  assert.ok(buttons.innerHTML.includes('disabled>Höchstens 100'));
  click('delete');
  assert.equal(messages.length,0);
  assert.equal(selectedPaths.size,101);
  click('select-members');
  measure.members.splice(-59);
  syncOptions();
  board.actions = [{ id: 'a' , at: 5, title: 'Prüfordner', paths: ['/private/tmp/cr-a'], kind: 'delete', low: 0.9*g, high: g, open: false,
    freeBefore: 115*g, freeAfter: 116*g, pathBefore: g, pathAfter: 0, failed: ['/tmp/eins – neu belegt', '/tmp/zwei – verändert'] }];
  const log = actionLog();
  const measured = board.actions[0];
  board.actions = [{ ...measured,freeAfter:null }];
  assert.ok(actionLog().includes('Messwert offen') && !actionLog().includes('Nachmessen'));
  board.actions[0].kind = 'extern';
  assert.ok(actionLog().includes('Nachmessen'));
  board.actions = [measured];
  assert.ok(log.includes('900 MB bis 1 GB') && log.includes('+1 GB'));

  assert.ok(log.includes('/tmp/eins – neu belegt') && log.includes('/tmp/zwei – verändert'));
  const second = { ...measure, id: 'group2', members: [member(evil, 'neu erzeugbar')] };
  board.advice.measures.push(second);
  board.scanAt = 1;
  board.cleanup = { scanAt: 1, evidenceAt: 1, suggestedBytes: g, remaining: 84*g, bundles: [
    { id: 'group', title: 'Nord · Testbuilds', allocatedBytes: 2*g, privateBytes: g, suggestedCount: 1, unknownCount: 1, recurringCount: 1 }
  ], options: [
    { path: '/private/tmp/cr-a', label: 'Cache', bundleID: 'group', measureID: measure.id, bytes: g, privateBytes: g, retainedEstimate: 200e6, suggested: true },
    { path: '/private/tmp/cr-b', label: 'Blockiert', measureID: measure.id, bytes: g, suggested: true },
    { path: evil, label: '<Text>', bundleID: 'group', measureID: 'group2', bytes: g, recentDeletes: 2 }
  ] };
  board.protection = { paths: ['/home/keep'] };
  const page = measuresPage();
  assert.ok(page.includes('Nach 7 Tagen voraussichtlich noch 200 MB'));
  assert.ok(page.includes('Nord · Testbuilds') && page.includes('Schutz aufheben') && page.includes('Nach dem Löschen etwa 116 GB'));
  const invoke = (action, value) => listeners.click({ target: { closest: () => ({ dataset: {action, value} }) } });
  {
    // Measured, projected, and optionally requested space have different meanings.
    const original = board;
    board = {...board, target:0, missing:undefined, cleanup:{...board.cleanup, remaining:undefined},
      recovery:{folders:g,total:g}, projectFolders:[evil]};
    const head = clearHead();
    assert(head.includes('Jetzt frei') && head.includes('Möglicher Gewinn') && head.includes('Danach wären etwa 116 GB frei.'));
    assert(head.includes('Nord · Testbuilds') && head.includes('data-action="next-source" data-value="folders"'));
    assert(!head.includes(evil) && !head.includes('data-action="delete"'));
    for (const text of [head, goalCard(), cleanupSummary(cleanupRows()), planPanel(), brief(), projectBrief({project:'Test'}, {from:1,to:2})]) {
      assert(!/200 GB|Ziel erreicht|Ziel voraussichtlich|Abstand zum Ziel|Ziel 0 Byte|Final Cut|Ziel –/.test(text));
    }
    assert(!goalCard().includes('class="dial"'));
    const paths = projectFolders();
    assert(!paths.includes(evil) && paths.includes('workspace-add') && paths.includes('workspace-remove'));
    invoke('workspace-remove', '/missing');
    assert.equal(messages.length,0);
    invoke('workspace-add');
    assert.deepEqual(messages.pop(),{action:'workspace-add',value:null});
    invoke('workspace-remove',evil);
    assert.deepEqual(messages.pop(),{action:'workspace-remove',value:evil});
    byId('target-dialog').close=()=>{};
    byId('target-input').value='';
    const save=()=>listeners.submit({target:{id:'target-form'},preventDefault(){}});
    save();
    assert.equal(messages.length,0);
    byId('target-input').value='245';
    save();
    assert.deepEqual(messages.pop(),{action:'target',value:245});
    invoke('reset-target');
    assert.deepEqual(messages.pop(),{action:'target',value:0});

    // Do not interpolate a sparkline across sleep, or show a curve with no interval.
    board.history = {points:[{at:1,free:g},{at:2,free:g},{at:8,free:2*g},{at:9,free:2*g}],gaps:[[2,8]]};
    const spark = compassSpark();
    assert(spark.includes('data-page="history"') && spark.includes('+1 GB') && !spark.includes('NaN'));
    assert.equal(spark.match(/path d="([^"]+)"/)[1].split('M').length,3);
    assert(spark.includes('gap-bridge') && spark.includes('stroke-dasharray'));
    assert.match(gapText(board.history,[2,8]), /[+]1 GB/);
    board.history.points = board.history.points.slice(1,3);
    assert(compassSpark().includes('gap-bridge'));
    board.history.gapDetails = [{from:2,to:8,freeChange:-4500000000,evidence:{reason:'capacity'}}];
    assert.match(gapText(board.history,[2,8]), /−4,5 GB/);
    assert.match(gapText(board.history,[2,8]), /nicht ermitteln/);
    board.history.gapDetails[0].evidence.reason='<img onerror=alert()>';
    assert(!gapText(board.history,[2,8]).includes('img'));
    assert.equal(nearestGap(board.history,8.5,1)[0],2);
    assert.equal(nearestGap(board.history,10,1),undefined);
    assert(!gapBridges(board.history,n=>n,n=>n).includes('NaN'));
    board.history.points.pop();
    assert.equal(compassSpark(),'');

    // Empty, stale and incomplete records must not turn into a promise.
    board.scanAt = 2;
    assert.equal(freeable().total,0);
    assert(clearHead().includes('Erneut prüfen') && !clearHead().includes('Nord · Testbuilds'));
    board.scanAt = 1;
    board.advising = true;
    assert.equal(freeable().total,0);
    board.advising = false;
    board.protection={unreadable:true};
    assert.equal(cleanupRows().length,0);
    assert(clearHead().includes('Löschungen sind gesperrt.') && !clearHead().includes('next-source'));
    board.protection={};
    board.freshness={scanAt:1,scanComplete:false};
    assert(clearHead().includes('nur einen Teil'));
    board.merge={bytes:4*g};
    board.recovery={};
    assert.equal(freeable().total,0);
    board.recovery={folders:g,merge:3*g,total:4*g};
    assert.equal(freeable().total,4*g);
    assert(clearHead().includes('zählt er nur einmal') && clearHead().includes('Gleiche Dateien prüfen'));
    board.recovery=undefined;
    assert.equal(freeable().total,4*g);
    board.merge.progress={};
    assert.equal(freeable().total,g);

    board = {...board,merge:null,cleanup:{...board.cleanup,bundles:[],options:[]},
      advice:{...board.advice,measures:[],plan:[]},inbox:{packages:[],keepBuilds:2}};
    assert(clearHead().includes('Dateien ansehen'));
    assert(!measuresPage().includes('data-managed="inbox"'));
    assert(buildPolicy(board.inbox).includes('id="build-keep"'));
    const members=Array.from({length:104},(_,i)=>member('/demo/'+i,'neu erzeugbar'));
    board.advice.measures=[{...measure,members}];
    board.cleanup.options=members.map(x=>({...x,measureID:measure.id,bundleID:'each',suggested:true,privateBytes:g}));
    assert(cleanupSummary(cleanupRows()).includes('Erste 100 Ordner auswählen'));
    for (const action of ['cleanup-select','bundle-select']) {
      invoke(action,'each');
      assert.equal(cleanupSelection.size,100);
      assert(!cleanupSelection.has('/demo/100'));
      invoke('cleanup-clear');
    }
    assert.equal(messages.length,0);
    board=original;
  }
  invoke('bundle-select', 'group');
  assert.deepEqual([...selectedPaths], ['/private/tmp/cr-a']);
  const mockRows = [{ textContent: 'Nord Demo' }, { textContent: 'Nord Build' }];
  listeners.input({target: { hasAttribute: key => key === 'data-bundle-search', value: 'nord demo', closest: () => ({querySelectorAll: () => mockRows}) }});
  assert.equal(mockRows[0].hidden, false);
  assert.equal(mockRows[1].hidden, true);
  assert.deepEqual([...selectedPaths], ['/private/tmp/cr-a']);
  invoke('bundle-clear', 'group');
  assert.equal(selectedPaths.size, 0);
  invoke('keep', '/private/tmp/cr-b');
  assert.equal(messages.length, 0);
  invoke('keep', '/private/tmp/cr-a');
  assert.deepEqual(messages.pop(), {action:'keep',value:'/private/tmp/cr-a'});
  invoke('release', '/home/keep');
  assert.deepEqual(messages.pop(), {action:'release',value:'/home/keep'});
  const projects = projectPanel({scanFrom:1, scanTo:2, projects:[{project:'<Demo>', amount:g, approximate:true, locations:[{path:'/private/tmp',amount:g}]}]});
  assert.ok(projects.includes('&lt;Demo&gt;') && projects.includes('focus-root') && projects.includes('≈ +1 GB'));
  assert.ok(page.includes('Vorschlag auswählen') && page.includes('84 GB fehlen') && page.includes('Wieder da'));
  assert.ok(page.includes('&lt;Text&gt;') && !page.includes('<Text>') && !page.includes('" onclick="'));
  assert.equal((page.match(/data-cleanup=/g) || []).length, 2);
  assert.equal(cleanupSelection.size, 0);
  click('cleanup-confirm');
  click('cleanup-select');
  assert.equal(messages.length, 0);
  assert.deepEqual([...cleanupSelection], ['/private/tmp/cr-a']);
  listeners.change({ target: { dataset: { cleanup: evil }, checked: true } });
  assert.ok(cleanupSummary(cleanupRows()).includes('1 Ordner ohne Schätzung'));
  board.advising = true;
  click('cleanup-confirm');
  board.advising = false;
  board.scanAt = 2;
  click('cleanup-confirm');
  assert.equal(messages.length, 0);
  board.scanAt = 1;
  click('cleanup-confirm');
  assert.deepEqual(messages.pop().value.paths, ['/private/tmp/cr-a', evil]);
  assert.equal(cleanupSelection.size, 0);
  const top = { project:'<Proj>', delta: g, bytes: 2*g, excluded:1, approximate:true,
    points:[{at:50,bytes:g},{at:100},{at:150,bytes:2*g}],peak:{at:150,bytes:2*g},
    parts:[{name:'Builds',bytes:2*g,delta:g}],
    locations:[{path:'/private/tmp',bytes:2*g,delta:g,parts:{Builds:2*g}}] };
  board.projectReport = {to:1,from:0.5,hours:24,scans:3,complete:true,rows:[top]};
  board.projectLimit = 5*g;
  board.projectWatch = {from:0.5,to:1,leaders:[{...top,alert:true}]};
  board.pendingFreeLoss = 0.9*g;
  board.latestPathAt = 1;
  assert.ok(watchPanel().includes('Ursache offen') && watchPanel().includes('Warnschwelle erreicht'));
  assert.ok(!watchPanel().includes('<Proj>'));
  assert.ok(projectsPage().includes('&lt;Proj&gt;'));
  const detail = projectDetails(top, board.projectReport);
  assert.ok(detail.includes('Höchststand') && detail.includes('Builds') && !detail.includes('<Proj>'));
  assert.ok(projectBrief(top,board.projectReport).includes('loeschpruefung'));
  assert.ok(!sparkline(top).includes('NaN'));
  chosenProject = top.project; view = 'projects';
  invoke('project-review','/private/tmp');
  assert.equal(projectSelection.size,0);
  assert.ok(!projectsPage().includes(' onclick="'));
  invoke('scope-select');
  assert.deepEqual([...projectSelection], ['/private/tmp/cr-a']);
  assert.equal(selectedPaths.size,0);
  projectSelection.add('/tmp/anderes-projekt');
  invoke('scope-confirm');
  assert.equal(messages.length,0);
  projectSelection.delete('/tmp/anderes-projekt');
  board.scanAt=2;
  invoke('scope-confirm');
  assert.equal(messages.length,0);
  board.scanAt=1;
  invoke('scope-confirm');
  assert.deepEqual(messages.pop().value.paths, ['/private/tmp/cr-a']);
  assert.equal(projectSelection.size,0);
  const attempt = projectScope.attempt.planID;
  assert.match(attempt, /^p_[a-f0-9]{32}$/);
  board.actions.push({id:'a2',planID:'other',kind:'delete',title:'Projekt · <Proj>',paths:['/private/tmp/cr-a'],at:5});
  assert.equal(scopeReceipt(projectScope),'');
  board.actions.push({id:'b',planID:attempt,kind:'delete',title:'Projekt · <Proj>',paths:['/private/tmp/cr-a'],at:5,low:g,pathBefore:g,freeBefore:115*g,freeAfter:115.8*g});
  const editor = preferenceEditor({path:evil,bundleID:'build:<Projekt>'});
  assert.ok(editor.includes('Später prüfen') && editor.includes('Bevorzugt prüfen') && !editor.includes('<Projekt>'));
  board.protection = {paths:[],preferences:[{scope:'path',selector:evil,id:'r',effect:'defer',until:1800000000}]};
  assert.ok(keepPanel().includes('Regel entfernen') && !keepPanel().includes(' onclick="'));
  assert.ok(projectsPage().includes('1 Ordner entfernt') && projectsPage().includes('+800 MB frei'));
  assert.ok(!projectsPage().includes('Projekt · <Proj>'));
  invoke('scope-close');
  view = 'history';
  board.sessions = [{client:'claude',task:'export',project:'<Projekt>',heartbeat:200,state:'uncertain'}];
  board.reviews = [{id:'A',generation:'G',at:142,path:evil,purpose:'review',kind:'screenshot'}];
  const proposed = {id:'A',generation:'G',state:'review',mergeReview:{basis:'tree',commit:'<abc>',reference:'origin/main'}};
  board.inbox = {packages:[{outputs:[proposed]}]};
  assert.ok(taskPanel().includes('Abnahme prüfen') && taskPanel().includes('identischer Dateistand'));
  assert.ok(!taskPanel().includes('<abc>'));
  assert.ok(mergeReviewHint(proposed).includes('Prüfe den Inhalt einzeln'));
  assert.ok(mergeReviewHint({...proposed,mergeReview:{...proposed.mergeReview,manifestChecked:true}}).includes('Metadaten stimmen'));
  assert.equal(mergeReviewHint({...proposed,state:'changed'}),'');
  assert.ok(mergeReviewHint({...proposed,mergeReview:{...proposed.mergeReview,basis:'reflog-tree'}}).includes('Git-Protokoll'));
  board.inbox = undefined;
  const tasks = taskPanel();
  assert.ok(tasks.includes('Kontakt unklar') && tasks.includes('Abnahme abschließen'));
  assert.ok(!tasks.includes('<Projekt>') && !tasks.includes('" onclick="'));
  invoke('completeReview','unknown');
  assert.equal(messages.length,0);
  invoke('completeReview','A');
  assert.deepEqual(messages.pop(),{action:'completeReview',value:{id:'A',generation:'G'}});
  const form = rangeForm();
  assert.ok(form.includes('<label>Start <input type="datetime-local"') && form.includes('<label>Ende <input type="datetime-local"'));
  openRange();
  assert.equal(Date.parse(byId('range-start').value) / 1000, 100);
  const submit = () => listeners.submit({ target: { id: 'range-form' }, preventDefault() {} });
  byId('range-end').value = byId('range-start').value;
  submit();
  assert.equal(messages.length, 0);
  assert.ok(byId('range-end').error.includes('nach dem Start'));
  byId('range-end').value = formatInputTime(300);
  submit();
  assert.deepEqual(messages.pop(), { action: 'select', value: [100, 300] });
  const omitted = { path: '/private/tmp/test-auslassung', reason: 'Beim letzten Scan blockiert.', kind: 'skipped' };
  board.freshness = { scanAt: 123, scanAge: 1, scanSeconds: 2, scanComplete: true, skipped: [omitted],
    blocked: [], denied: 0, accessChanged: [], archiveBytes: 0 };
  scan = { denied: [omitted], files: 1, directories: 1, vanished: 0 };
  const manual = {id:'git-copy', action:'none', excludedFromGoal:true, title:'Git-Kopien', step:'Git prüfen', evidence:[], how:[],
    verdict:'sichten', bytes:g, members:Array.from({length:82}, (_,i)=>({path:'/tree/'+i, reasons:['Nur prüfen'], bytes:g, verdict:'sichten'}))};
  const reviewCard = measureCard(manual,0);
  assert.ok(reviewCard.includes('/tree/81') && !reviewCard.includes('data-check=') && !reviewCard.includes('Freigabe'));
  board.scanAt=900;
  board.residues={id:'a',summary:{scanAt:900,evidenceAt:901,incomplete:true,coverageGaps:4,inventoryGaps:2},labels:{web:['Builds','Neu bauen']},
    messages:{inspect:'Prüfen'},rows:[{kind:'web',allocatedBytes:g,files:20,newest:200,ageDays:12,oldBytes30:100,path:evil,project:'<Demo>',reason:'inspect',state:'review'}]};
  board.residues.rows[0].trace={signals:['shared'],firstSeen:555,observations:1,comparison:'baseline',
    origin:{client:'codex',task:evil,evidence:'declared',relation:'ancestor'},references:[{project:evil,kind:'symlink'}]};
  board.priorities={title:'Top54',note:evil,items:[{project:evil,kind:'web',path:evil,next:evil,allocatedBytes:g}]};
  const deepCard=residuePanel();
  assert.ok(deepCard.includes('Top54') && !deepCard.includes(evil));
  delete board.priorities;
  assert.ok(deepCard.includes('Symbolischer Link') && deepCard.includes('Agentenmeldung'));
  assert.ok(deepCard.includes("davon 2 in bekannten Projekt- und Werkzeugordnern"));
  assert.ok(deepCard.includes('&lt;Demo&gt;') && deepCard.includes('12 T.'));
  assert.ok(!deepCard.includes('data-check=') && !deepCard.includes(evil) && !deepCard.includes('data-action="delete"'));
  residueFilter.mode='30';
  assert.ok(residuePanel().includes('keine Treffer'));
  residueFilter.mode='7';
  const system = systemPage();
  assert.ok(system.includes('mit Auslassungen abgeschlossen') && system.includes(omitted.path));
  assert.ok(!system.includes('Blockierende Ordner') && !system.includes('unvollständig'));
`, context);
console.log('Diagnose, Zugriffshinweis, Maßnahmenkarte, Löschauswahl, Schätzung gegen Messung und Pfad-Escaping geprüft.');
vm.runInContext(`
  const report3={decision:{subjectID:'L_1',schema:1,from:100,lowAt:120,to:220,freeLossBytes:30e9,
    peakLossBytes:35e9,recoveryBytes:5e9,probeAtLow:false,pendingFreeLossBytes:2e9,
    pathInterval:{from:100,to:200,visibleDeltaBytes:22e9,otherDeltaBytes:3e9,residualBytes:3e9}},
    items:[{path:'/test/<img onerror=evil>',from:100,to:200,relation:'firstObserved',afterBytes:22e9}]};
  const traceHtml=traceLoss(report3);
  assert(!traceHtml.includes('<img') && !traceHtml.includes('data-action="delete"'));
  for(const s of ['30 GB','35 GB','5 GB','22 GB','3 GB','2 GB','fehlt eine Pfadmessung']) assert(traceHtml.includes(s));
  assert(traceRun({project:'demo',steps:[],decision:{}},false).includes('fehlen Werkzeugmeldungen'));
  assert(traceRun({decision:{containerPeakBytes:12e9,sharedBytes:1e9}},true).includes('12 GB'));
  board.traces={health:JSON.stringify({decision:{queued:null,expectedOutputs:0},clients:[],days:7})};
  assert(!traceHealth().includes('%'));
`,context);
vm.runInContext(`
  const bill=deskResult({decision:{freeDeltaBytes:2.5e9,netFreeDeltaBytes:-2.35e9,returned:null},
    readings:[{phase:'before',at:10,freeBytes:82.5e9},{phase:'five_minutes',at:310,freeBytes:80.15e9}],
    items:[{path:'/test/<img onerror=evil>',state:'unknown'}]});
  assert(bill.includes('80,15 GB') && bill.includes('2,35 GB seit Beginn') && bill.includes('Es ist noch unklar, ob der Inhalt wieder da ist'));
  assert(!bill.includes('<img') && !bill.includes('data-action="delete"'));
  deskRoute='reviews';
  const review=deskList({total:1,items:[{caseID:'q',checkedAt:30,state:'blocked',purpose:'<img>',path:'/demo',kind:'legacy-test',canReview:false}]});
  assert(!review.includes('<img') && !review.includes('data-action="desk-approve"'));
  deskRoute='areas';
  const emptyHistory=deskList({total:1,items:[{areaID:'a',kind:'Docker',reason:'nothing_recoverable',allocatedBytes:9e9}]});
  assert(emptyHistory.includes('0 GB möglicher Gewinn') && emptyHistory.includes('9 GB'));
`,context);
vm.runInContext(`
  const merge=(state={},extra={})=>{board.merge={state:'ready',bytes:1.6e9,count:38,waitingBytes:0,waitingCount:0,unresolved:0,groups:[],waiting:[],comparing:false,...state};Object.assign(board,extra);return mergeCard();};
  const offer=merge({groups:[{project:'<img onerror=abc>',count:38,bytes:1.6e9}]},{advising:false});
  assert(offer.includes('1,6 GB geschätzt')&&offer.includes('data-action="mergeTwins"')&&!offer.includes('<img'));
  assert(!offer.includes('data-action="delete"'));
  assert(!merge({},{advising:true}).includes('data-action="mergeTwins"'));
  board.advising=false;
  const waits=merge({bytes:0,count:0,state:'waiting',waitingBytes:41.6e9,waitingCount:9,waiting:[{reason:'session_active',trigger:'session_end',count:9,bytes:41.6e9,projects:['Alpha','<b>']}]});
  assert(waits.includes('41,6 GB warten')&&waits.includes('Aufgaben in Alpha und &lt;b&gt; laufen noch.')&&!waits.includes('mergeTwins'));
  const busy=merge({progress:{done:12,total:38,bytes:5e8,stopping:false}});
  assert(busy.includes('12 von 38 Dateien')&&busy.includes('data-action="stopMerge"')&&busy.includes('aria-valuenow="12"'));
  assert(!merge({progress:{done:12,total:38,bytes:5e8,stopping:true}}).includes('data-action="stopMerge"'));
  const done=merge({bytes:0,count:0,state:'empty',unresolved:1,result:{count:36,skipped:2,unresolved:1,bytes:1.5e9,freed:1.4e9,cancelled:false,at:5}});
  assert(done.includes('36 Dateien zusammengelegt')&&done.includes('+1,4 GB gemessen')&&done.includes('2 Dateien ausgelassen')&&done.includes('1 Datei noch nicht abgeschlossen'));
  assert(merge({state:'index_missing',bytes:0,count:0}).includes('Noch nicht verglichen'));
  const kept=merge({unresolved:1,kept:'/ablage/<x>'});
  assert(kept.includes('data-action="reveal"')&&!kept.includes('<x>')&&kept.includes('ältere Fassung bleibt in der Ablage'));
  const working=merge({comparing:true,compared:2e9,toCompare:9e9});
  assert(working.includes('1,6 GB geschätzt')&&working.includes('2 GB von 9 GB verglichen')&&working.includes('data-action="stopMerge"')&&working.includes('data-action="mergeTwins"'));
  assert(merge({paused:true,compared:2e9,toCompare:9e9}).includes('data-action="compareTwins"')&&!merge({}).includes('compareTwins'));
  assert(merge({bytes:0,count:0,state:'empty'}).includes('ab 64 KB'));
  board.merge=undefined;assert.equal(mergeCard(),'');
  const bill33=deskResult({decision:{subjectID:'merge_a',summary:'<img>',freeDeltaBytes:1.4e9,privateBefore:1.5e9,privateAfter:0,privateLater:null},readings:[{phase:'before',at:10,freeBytes:80e9}]});
  assert(bill33.includes('+1,40 GB gemessen')&&!bill33.includes('<img>')&&bill33.includes('Offen'));
  const model=pvBuild({decision:{plannedPeakBytes:null,reuse:{state:'verified_match'},forecast:{n:9}}});
  assert(model.includes('Prognose offen')&&model.includes('Passt')&&!model.includes('pv-scale'));
  assert.equal(pvAmount({reclaimableBytes:0,allocatedBytes:41e9})[1],0);
  assert.equal(pvValue(null),'Offen');
`,context);
{
  const fixture = require('./stacks.fixture.js');
  context.fixture = JSON.parse(JSON.stringify(fixture));
  Object.assign(context,{setTimeout:()=>0,clearTimeout:()=>{}});
  vm.runInContext(`{
    const draw=(change={},first={})=>{const s=JSON.parse(JSON.stringify(fixture.stacks));Object.assign(s,change);if(s.items[0])Object.assign(s.items[0],first);board.stacks=s;board.advising=false;stackOpen.clear();stackOpen.add('st_a');stackPicking='';return stackPanel();};
    const card=draw();
    assert(card.includes('data-action="stackRun" data-value="st_a"')&&card.includes('data-action="stackLater"'));
    // Groups follow what the person can do. Every stack stands in exactly one.
    const group=(change={},first={})=>{draw(change,first);return stackGroup(board.stacks.items[0]);};
    const promised=[{packageID:'s_1',stackID:'st_a',count:1,bytes:1e9,expiresAt:fixture.now,phase:'waiting',dropped:[]}];
    assert.deepEqual([group(),group({approvals:promised}),group({}, {gain:0,waits:2}),group({}, {gain:0,waits:0}),group({}, {gain:null,waits:0}),group({}, {silent:true}),group({}, {skipped:1})],['go','later','later','own','rest','kept','rest']);
    assert.deepEqual([null,{reason:''},{reason:'session_active'}].map(steps=>group({}, {sign:'checkpoint',gain:null,steps})),['own','own','rest']);
    const many=draw({items:Array.from({length:9},(_,i)=>({...fixture.stacks.items[1],id:'n'+i,gain:0,waits:0,own:(i+1)*1e9}))});
    assert(many.indexOf('data-value="n8"')<many.indexOf('data-value="n7"')&&many.includes('4 weitere zeigen')&&!many.includes('data-value="n0"'));
    stackOpen.add('n0'); assert(stackPanel().includes('data-value="n0"')&&stackPanel().includes('3 weitere zeigen')); stackOpen.clear();
    // Offered file states of Codex open their own dialog, never the one for packages.
    const offer=draw({wish:{stackID:'st_a',packageID:'st_a',source:'<i>x</i>',at:1}},{sign:'checkpoint',gain:0,waits:0});
    assert(/class="primary" data-action="stackSteps" data-value="st_a"/.test(offer)&&!offer.includes('<i>x')&&stackLine().includes('data-action="stackWish"')&&!stackLine().includes('<i>x'));
    draw();
    assert(!card.includes('data-action="delete"')&&!card.includes('data-action="stackChosen"'));
    // The edge parts exactly the newest three from the rest, although the fourth has no proof.
    const o=fixture.stacks.items[0].options;
    assert.equal(o[1].kept.length-stackEdge(o[1]),3);
    assert.equal(o[0].kept.length-stackEdge(o[0]),1);
    assert.equal(o[2].kept.length-stackEdge(o[2]),5);
    // Rounded rows add up to the number above them.
    for (const total of [27.04e9,3.33e9,812.4e6]) { const parts=[.503,.297,.2].map(n=>n*total), unit=total>=1e9?1e8:1e5;
      assert.equal(Math.round(stackShares(parts,total).reduce((a,b)=>a+b,0)/unit),Math.round(total/unit)); }
    // Occupied bytes never pose as gain when blocks are shared.
    const shared=draw({}, {gain:4e9,proofs:[{proof:'superseded',count:32,bytes:22e9}]});
    assert(shared.includes('4 GB löschen')&&!shared.includes('22 GB'));
    assert(draw({}, {title:'<img onerror=x>',place:'/tmp/"><script>'}).includes('&lt;img')&&!stackPanel().includes('<script>'));
    assert(draw({}, {held:[{reason:'neuer_code',count:1,bytes:1e9,until:null,projects:[]}]}).includes('Noch nicht freigegeben.')&&!stackPanel().includes('neuer_code'));
    // While something runs no second deletion can start.
    draw({progress:{phase:'moving',done:4,total:38,bytes:0}}); assert(/stackRun"[^>]*disabled/.test(stackPanel()));
    // A scan or fresh evidence only delays a click. It waits, says so and can be taken back.
    draw(); board.advising=true; assert(/stackRun"/.test(stackPanel())&&!/stackRun"[^>]*disabled/.test(stackPanel())); board.advising=false;
    board.stackPreparing='st_a';
    assert(stackUrgent() && stackLine().includes('Prüfung läuft …'));
    assert(/stackRun"[^>]*disabled>Prüfung läuft …/.test(stackPanel()));
    board.stackPreparing=null;
    board.stackWanted='st_a';
    for (const text of [stackLine(),stackPanel()]) assert(text.includes('öffnet sich automatisch, sobald die Messung fertig ist')&&text.includes('data-action="stackUnwait"'));
    assert(/stackRun"[^>]*disabled/.test(stackPanel())); board.stackWanted=null;
    const run=draw({progress:{phase:'moving',done:4,total:38,bytes:0}});
    assert(run.includes('4 von 38')&&run.includes('lässt sich alles zurücknehmen')&&run.includes('data-action="stackStop"'));
    assert(draw({progress:{phase:'removing',done:4,total:38,bytes:0}}).includes('kommt nicht zurück'));
    const later=draw({approvals:[{packageID:'s_1',stackID:'st_a',title:'x',count:42,bytes:27e9,approvedAt:1,expiresAt:fixture.now+day0,phase:'waiting',waitingFor:'session_active',dropped:[]}]});
    assert(later.includes('Zum Löschen vorgemerkt · 42 Pakete')&&later.includes('stackRevoke')&&!later.includes('data-action="stackRun"'));
    const done=draw({result:{title:'Nordlicht',count:36,skipped:2,unresolved:0,bytes:20e9,freed:19.5e9,cancelled:false,at:1,reasons:{changed:2}}});
    assert(done.includes('36 Pakete')&&done.includes('+19,5 GB gemessen')&&done.includes('2 Pakete blieben stehen'));
    assert(draw({state:'index_missing',items:[]}).includes('nächsten Vollscan'));
    assert(draw({state:'empty',items:[],gain:0}).includes('Keine Stapel'));
    draw(); assert(stackLine().includes('kannst du jetzt löschen'));
    draw({gain:0,ready:0}); assert(!stackLine().includes('löschen')&&stackLine().includes('wächst'));
    draw({gain:0,ready:0}); assert(stackLine().includes('Bis zu 6,2 GB belegen die neuen Dateien der letzten sieben Tage allein'));
    draw({gain:0,ready:0}, {fresh:.4*g,growth:9.8*g}); assert.equal(stackLine(),'','Klone allein melden nichts');
    const size=draw(); assert(size.includes('33,1 GB allein belegt</b><small>41,6 GB belegt · 46 Pakete')&&size.includes('Allein belegt · offen')&&size.includes('Die neuen Dateien aus diesem Zeitraum belegen bis zu 6,2 GB allein'));
    assert(draw({}, {ownUpper:true}).includes('bis zu 33,1 GB allein belegt')&&draw({}, {ownPartial:true}).includes('mind. 33,1 GB allein belegt')&&draw({}, {ownLoose:4e9}).includes('Weitere 4 GB nutzen mehrere Pakete gemeinsam'));
    const gone=draw({}, {skipped:fixture.now-day0,gain:null}); assert(gone.includes('übersprungen')&&gone.includes('data-action="stackRecheck" data-value="st_a"')&&!/data-action="(stackRun|stackLater)" data-value="st_a"/.test(gone));
    assert(outageText('Von <b>1</b>').includes('Von &lt;b&gt;1'));
    draw({gain:0,ready:0,items:[]}); assert.equal(stackLine(),'');
    // Proven but busy: the later decision comes first and nothing offers a deletion now.
    const busy=draw(fixture.busy);
    assert(stackLine().includes('kannst du löschen, sobald die Aufgaben in Nordlicht fertig sind')&&stackLine().includes('Jetzt entscheiden'));
    assert(busy.includes('vormerken …')&&!busy.includes('data-action="stackRun"')&&busy.indexOf('stackLater')<busy.indexOf('pile-time'));
    draw({...fixture.busy,later:0,approvals:[{packageID:'p',stackID:'st_a',title:'x',count:38,bytes:27e9,approvedAt:1,expiresAt:fixture.now+day0,phase:'waiting',waitingFor:'second_look',dropped:[]}]});
    assert(stackLine().includes('38 Pakete sind vorgemerkt')&&!stackPanel().includes('data-action="stackLater"'));
    // Nothing proven: no accusation, no deletion, straight to the list.
    const own=draw(fixture.single);
    assert(own.includes('Größte zuerst ansehen')&&!own.includes('stackRun')&&!own.includes('ohne Beweis'));
    const copy=x=>JSON.parse(JSON.stringify(x));
    // How loud it warns follows what lies there. Not looked at yet is never called harmless.
    const careful=worth=>draw(copy(fixture.single),{worth});
    assert(own.includes(careWords.care_open[0])&&!own.includes('pile-care high')&&own.includes(careWords.badge));
    const loud=careful({own:7,names:['<i>a.mp4','b.wav'],partial:false,git:'no_commit',high:true,members:{}});
    assert(loud.includes('pile-care high')&&loud.includes(careWords.care_high[0])&&loud.includes('Darin liegen 7 eigene Dateien')&&loud.includes('&lt;i&gt;a.mp4, b.wav')&&loud.includes(careWords.git_no_commit));
    const calm=careful({own:0,names:[],partial:false,git:'ignored',members:{}});
    assert(!calm.includes('pile-care high')&&calm.includes(careWords.care_plain[0])&&calm.includes(careWords.git_ignored));
    assert([careful({own:0,names:[],partial:true,git:'unknown',high:true,members:{}})].every(t=>t.includes('pile-care high')&&t.includes(careWords.partial)),'nicht alles gesehen heißt nicht harmlos');
    assert(careful({own:0,names:[],partial:false,notes:true,git:'none',high:true,members:{}}).includes('pile-care high'),'Texte und Tabellen warnen deutlich');
    // Eight cards, five in sight. The one with the result stays, closed or not.
    const row=copy(Array.from({length:8},(_,i)=>({...fixture.single.items[0],id:'n'+i,own:(9-i)*1e9})));
    const hidden={title:'x',count:0,skipped:1,unresolved:0,bytes:0,freed:0,cancelled:false,at:1,reasons:{changed:1},steps:false,stackID:'n6',programs:[]};
    draw({...copy(fixture.single),items:row}); stackOpen.clear(); assert(!stackPanel().includes('data-stack="n6"'));
    draw({...copy(fixture.single),items:row,result:hidden}); stackOpen.clear(); assert(stackPanel().includes('data-stack="n6"')&&stackPanel().includes('Nichts gelöscht.'));
    draw({...copy(fixture.single),items:row,message:'Hinweis',messageID:'n7'}); stackOpen.clear(); assert(stackPanel().includes('data-stack="n7"')&&stackPanel().includes('Hinweis'));
    assert(draw({}, {skipped:fixture.now-day0,gain:null}).includes('data-stack="st_a"'));
    assert(careful({own:3,names:['a.mp4'],partial:false,git:'some',high:true,members:{}}).includes(careWords.git_some));
    // Whole folders can be picked from a proven stack as well. The warning comes with the list.
    draw(); stackPicking='st_a'; let hand=stackPanel();
    assert(hand.includes(careWords.care_mixed[0])&&hand.indexOf(careWords.care_mixed[0])<hand.indexOf('pile-list')&&(hand.match(/data-action="stackPick"/g)||[]).length===1);
    draw({}, {worth:{own:1,names:['Interview.wav'],partial:false,git:'none',high:true,members:{}}}); stackPicking='st_a';
    assert(stackPanel().includes('pile-care high')&&stackPanel().includes('Interview.wav'));
    // A new scan takes a package off the list. It is no longer picked, and nothing counts what nobody sees.
    const first=board.stacks.items[0].picks.find(p=>!p.kept).path; stackPicks.clear(); stackPicks.add(first); stackPicks.add('/weg');
    assert(stackPanel().includes('1 Paket löschen …')&&!stackPicks.has('/weg'));
    board.stacks.items[0].picks.find(p=>p.path===first).kept=true; assert(stackPanel().includes('Auswahl löschen …')&&stackPicks.size===0); stackPicking='';
    // What exactly this choice costs. An answer about another choice never stands there.
    draw(copy(fixture.pair)); stackOpen.add('st_f'); stackPicking='st_f'; stackPicks.clear(); assert(!stackPanel().includes('pile-loss'));
    fixture.loss.picks.forEach(p=>stackPicks.add(p)); assert(stackPanel().includes(careWords.loss_checking));
    const weigh=(change={})=>{board.stacks.items[0].loss={...copy(fixture.loss),...change};return stackPanel();}, spent=weigh();
    assert(spent.includes('1312 Dateien (')&&spent.includes(careWords.only_here)&&spent.includes(careWords.other_stays)&&spent.includes('Enthält 1264 Dateien')&&spent.includes(fill(careWords.loss_more[1],{n:4})));
    assert((spent.match(/data-action="stackLook"[^>]*data-path/g)||[]).length===4&&spent.includes(careWords.look_all)&&!spent.includes(careWords.loss_partial)&&spent.indexOf('pile-loss')<spent.indexOf('data-action="stackChosen"'));
    assert(weigh({picks:[fixture.loss.picks[0]]}).includes(careWords.loss_checking)&&!stackPanel().includes('Ueberfahrt.mp4</span>')&&!stackPanel().includes(careWords.loss_none));
    const none=weigh({count:0,bytes:0,files:[],more:0}); assert(none.includes(careWords.loss_none)&&none.includes(careWords.loss_hint)&&!none.includes('pile-loss high'));
    assert(weigh({partial:true}).includes(careWords.loss_partial)&&!weigh({failed:true}).includes('pile-loss')&&weigh({count:1,more:0}).includes('Eine Datei ('));
    const shut=weigh({count:0,bytes:0,files:[],more:0,blind:['probe-ton']}); assert(shut.includes(fill(careWords.loss_blind[0],{names:'probe-ton'}))&&!shut.includes(careWords.loss_none));
    assert(weigh({blind:['a','b']}).includes('Mindestens 1312 Dateien')&&stackPanel().includes('a und b'));
    board.stacks.active='st_x'; assert(!/data-action="stackLook"(?![^>]*disabled)/.test(weigh())); board.stacks.active=null;
    weigh(); board.stacks.items[0].gone=fixture.loss.files[0].path; assert(stackPanel().split(careWords.look_gone).length===2);
    board.stacks.items[0].gone=''; assert(stackPanel().split(careWords.look_gone).length===2); stackPicking=''; stackPicks.clear();
    // A fourth card closes the first one, ticks and all. Opened again it asks again.
    draw(copy(fixture.pair)); stackAsked=''; stackPicking='st_f'; fixture.loss.picks.forEach(p=>stackPicks.add(p));
    stackOpen.add('st_f'); stackWeigh(); assert(stackAsked!==''); stackOpen.delete('st_f'); stackWeigh(); assert(stackAsked===''); stackOpen.add('st_f'); stackWeigh(); assert(stackAsked!=='');
    clearTimeout(stackAsking); stackAsked=''; stackPicking=''; stackPicks.clear();
    // A part is gone although no package counts. The card says so and never the opposite.
    const torn={title:'x',count:0,skipped:0,unresolved:1,bytes:5e8,freed:null,cancelled:false,at:1,reasons:{},steps:false,stackID:'st_a',programs:[]};
    const half=draw({result:torn,unresolved:[{path:'/a',bytes:1e9,reason:'remove_failed'}]}); assert(half.includes(careWords.open_part)&&!half.includes('Nichts gelöscht'));
    const whole=draw({result:{...torn,bytes:0},unresolved:[{path:'/a',bytes:1e9,reason:'original_exists'}]}); assert(whole.includes(careWords.open_whole)&&!whole.includes(careWords.open_part));
    // Seen before anything moved: no word about something being back in its place.
    const early={...torn,unresolved:0,skipped:1,bytes:0,reasons:{process_open:1}};
    assert(draw({result:early}).includes('DiskMoth hat nichts verschoben')&&draw({result:{...early,returned:true}}).includes('wieder an seinem Platz'));
    assert(draw({result:{...early,reasons:{git_busy:1}}}).includes('Im Git-Projekt liegt eine Sperre'));
    // The states of Codex cannot come back once their removal began, and nothing offers a stop.
    const last=draw({...copy(fixture.pair),active:'st_g',progress:{phase:'removing',done:0,total:1,bytes:0}});
    assert(last.includes(careWords.steps_removing[1])&&!last.includes('data-action="stackStop"')&&!last.includes('zurücknehmen'));
    assert(draw({message:'Abgebrochen',messageID:'st_a',messageCalm:true}).includes('<p class="pile-result" role="status">Abgebrochen'));
    assert(!card.includes('pile-care')&&!card.includes(careWords.badge));
    // Without its details the list says that it loads. It never claims to be empty.
    draw(copy(fixture.single),{picks:undefined,bars:undefined}); stackPicking='st_a';
    assert(stackPanel().includes(careWords.list_loading)&&!stackPanel().includes('die hier nicht einzeln stehen')&&!stackPanel().includes('stackChosen'));
    draw(copy(fixture.single),{worth:{own:1,names:['x.mp4'],partial:false,git:'none',members:{[fixture.single.items[0].picks[0].path]:1}}}); stackPicking='st_a';
    assert(stackPanel().includes('1 eigene Datei<')&&!stackPanel().includes(careWords.list_loading)); stackPicking='';
    // Folders and the states of Codex at the same place: each card says which one it is and the way over.
    draw(copy(fixture.pair)); stackOpen.add('st_f'); const two=stackPanel();
    assert(two.includes(careWords.kind_folders)&&two.includes(careWords.kind_steps)&&two.includes('data-action="stackGo" data-value="st_g"'));
    assert(!draw().includes('pile-kind'));
    // The result stands at the card of the click and names who was in the way.
    const kept={title:'x',count:0,skipped:1,unresolved:0,bytes:0,freed:0,cancelled:false,at:1,reasons:{process_open:1},returned:true,steps:true,stackID:'st_g',programs:['<Ton>','Git']};
    draw({...copy(fixture.pair),result:kept}); const told=stackPanel(), at=told.indexOf('Nichts gelöscht.');
    assert(at>told.indexOf('data-stack="st_g"')&&told.indexOf('Nichts gelöscht.',at+1)<0&&told.includes('&lt;Ton&gt; und Git')&&told.includes(careWords.retry));
    draw({...copy(fixture.pair),result:{...kept,programs:[]}}); assert(stackPanel().includes(careWords.busy_steps_unnamed.slice(20)));
    draw({...copy(fixture.pair),items:[fixture.pair.items[0]],result:{...kept,count:1,skipped:0,reasons:{}}}); assert(stackPanel().includes('Zwischenstände von Codex gelöscht')&&stackPanel().indexOf('Zwischenstände von Codex gelöscht')<stackPanel().indexOf('data-stack='));
    draw({...copy(fixture.pair),message:'<b>Nein',messageID:'st_f'}); assert(stackPanel().indexOf('&lt;b&gt;Nein')>stackPanel().indexOf('data-stack="st_f"'));
    draw({...copy(fixture.pair),message:'Alle',messageID:null}); assert(stackPanel().indexOf('>Alle<')<stackPanel().indexOf('data-stack='));
    const seen=draw({unseen:12e9},{origin:{client:'codex',tasks:7,count:14,of:16,bytes:8.4e9}});
    assert(seen.includes('14 von 16 neuen Paketen kamen an, während Codex hier gearbeitet hat. Im Schnitt 1,2 GB je Aufgabe.')&&seen.includes('Mindestens 12 GB')&&seen.includes('data-page="system"'));
    assert(!draw({},{origin:null}).includes('pile-unseen')&&!stackPanel().includes('gearbeitet hat'));
    // Codex' file states are a decision of their own: no danger button in front, never approved in advance.
    const steps={id:'x',reason:'',count:41,mixed:3,uniqueCount:9,bytes:5.2e9,unique:[{path:'karte/entwurf.png',bytes:4e6}],projects:[]};
    const point=draw({gain:0,ready:0},{sign:'checkpoint',steps,gain:0,waits:0,count:0});
    assert(point.includes('5,2 GB könntest du sparen.')&&point.includes('die Änderungen aus früheren Schritten nicht mehr anzeigen')&&point.includes('9 Dateiversionen')&&point.includes('data-action="stackSteps"'));
    assert(!/data-action="(stackRun|stackLater|stackPick)" data-value="st_a"/.test(point)&&!point.includes('class="danger'));
    assert(!point.includes('keinen Commit'));
    const bare=draw({}, {sign:'checkpoint',gain:0,waits:0,steps:{...steps,history:true}});
    assert(bare.indexOf('hat keinen Commit')>0&&bare.indexOf('hat keinen Commit')<bare.indexOf('9 Dateiversionen')&&!bare.includes('Deine Commits, deine Projektdateien'));
    const held=draw({}, {sign:'checkpoint',gain:0,waits:0,steps:{...steps,reason:'session_active',projects:['Nordlicht']}});
    assert(held.includes('Erst muss die Aufgabe fertig sein.')&&!held.includes('data-action="stackSteps"')&&!/stackLater" data-value="st_a"/.test(held));
    const sim=draw({}, {sign:'simulator',gain:0,waits:0}); assert(sim.includes('das ganze Gerät zurücksetzen')&&!/data-action="(stackRun|stackLater|stackPick|stackSteps)" data-value="st_a"/.test(sim));
    const lost=draw({rulesLost:true,gain:0,ready:0});
    assert(lost.includes('data-action="stackRules"')&&lost.includes('„Stapel immer behalten“ erneut fest')&&!draw({}).includes('stackRules'));
    for(const kind of [{},{gain:0,waits:3,laterGain:5e9},{sign:'checkpoint',gain:0,waits:0,steps},{gain:0,waits:0,proofs:[]}]){
      const locked=draw({rulesLost:true,gain:0,ready:0,wish:{stackID:'st_a',source:'Ein Agent'}},kind);
      assert(!/data-action="(stackRun|stackLater|stackPick|stackChosen|stackSteps|stackKeep)"/.test(locked)&&locked.includes('Das Löschen bleibt gesperrt, bis'));
    }
    // A note from before the restart is a sentence. Its title is foreign text.
    const over=draw({ended:[{stackID:'st_a',title:'„<b>x</b>“ in nordlicht',at:1}]});
    assert(over.includes('Deine Vormerkung endete mit dem Neustart.')&&over.includes('data-action="stackNoted"')&&!over.includes('<b>x</b>')&&over.includes('data-action="stackRun"'));
    // The bar says what happens, before and after the dialog.
    const step=(extra,p={})=>draw({progress:{phase:'checking',done:12,total:66,bytes:0,...p},...extra});
    assert(step({asking:66}).includes('Prüft 66 Pakete vor dem Dialog')&&!step({asking:66}).includes('aria-valuenow'));
    assert(step({open:true}).includes('Wartet auf deine Antwort')&&step({}).includes('Prüft 12 von 66 noch einmal'));
    assert(step({},{phase:'moving'}).includes('Legt 12 von 66 beiseite')&&step({},{phase:'removing'}).includes('Löscht 12 von 66'));
    // A rule set later wins over an approval, and the card says so, silent or not.
    const undone=code=>({packageID:'s_1',stackID:'st_a',title:'x',count:42,bytes:27e9,approvedAt:1,expiresAt:fixture.now+day0,phase:'revoked',waitingFor:code,dropped:[]});
    assert(draw({approvals:[undone('keep_raised')]}).includes('Deine Vormerkung ist aufgehoben. Inzwischen sollen mehr Fassungen bleiben.'));
    assert(draw({approvals:[undone('kept_by_user')]},{silent:true}).includes('Du behältst diesen Stapel inzwischen.'));
    assert(!draw({approvals:[undone(null)]}).includes('aufgehoben'));
    // A package that is partly gone never counts as whole.
    const item={path:'/tmp/a',bytes:1,kept:'/tmp/k'};
    assert(draw({unresolved:[{...item,reason:'remove_failed'}]}).includes('schon teilweise entfernt')&&!stackPanel().includes('vollständig in der Ablage'));
    assert(draw({unresolved:[{...item,reason:'kept_missing'}]}).includes('Das könnte die letzte Kopie sein')&&!stackPanel().includes('vollständig in der Ablage'));
    assert(draw({unresolved:[{...item,reason:'original_exists'}]}).includes('vollständig in der Ablage'));
    for (const code of ['session_active','session_uncertain','cooldown','process_open','reuse_locked','recent','activity_unknown','keep','deferred','retained','pending_review','recent_build','build_unverified','release_build','mixed_parent','policy_unreadable','policy_changed','reserved','needs_recovery','changed','witness_changed','proof_lost','needs_access','store_full','not_permitted','unreadable','foreign_owner','other_volume','disk_full','store_unavailable','locked','access_rule','repository','hard_link','cloud_only','unsupported','too_large','outside','protected','store','code','own_storage','cancelled','timeout','failed','original_exists','remove_failed','late_change','foreign_content','identity_unverified','folder_missing','restore_failed','journal_invalid','interrupted','no_proof','tagged','tracked','referenced','registered','session_output','newest','kept_missing','still_needed','git_failed','mixed_pack','noted','kept_by_user','keep_raised','keep_changed','expired','nothing_ready','next_run','second_look','cleanup']) assert(stackReasons[code],code);
    const phone=(d={},hold=null)=>({device:{udid:'56113C69-D234-43C4-A407-D6E1019B9D75',name:'iPhone <b>Probe</b>',runtime:'iOS 26 5',path:'/x',off:true,apps:[{name:'Pendel',id:'a',path:'/x/a'}],changed:fixture.now,data:1,own:9.4e9,ownUpper:false,ownPartial:false,...d},hold});
    const sims=(items,extra={},adv=false)=>{board.simulators={items,measuring:false,active:null,open:false,result:null,...extra};board.advising=adv;const h=simCard();board.advising=false;return h;};
    const ready=sims([phone()]); assert(ready.includes('9,4 GB allein belegt')&&/data-action="simReset"[^>]*>Zurücksetzen …/.test(ready)&&!/simReset"[^>]*disabled/.test(ready)&&!ready.includes('<b>Probe')&&ready.includes('1 App: Pendel'));
    assert(/simReset"[^>]*disabled/.test(sims([phone({},'booted')]))&&simCard().includes('Der Simulator läuft'));
    assert(/simReset"[^>]*disabled/.test(sims([phone({own:null})]))&&simCard().includes('Allein belegt · offen'));
    assert(/simReset"[^>]*disabled/.test(sims([phone()],{},true)));
    for (const outcome of ['done','waiting','changed','gone','no_effect','refused','unavailable']) { const h=sims([phone()],{result:{name:'<i>x</i>',outcome,detail:'booted',bytes:1e9,freed:9e8,at:1}}); assert(h.includes('sim-result')&&!h.includes('<i>x'),outcome); }
    assert(sims([phone()],{result:{name:'x',outcome:'no_effect',detail:'',bytes:0,freed:null,at:1}}).includes('Apple meldet Erfolg, aber'));
    board.simulators=undefined; assert.equal(simCard(),'');
    // The goal never adds a stack to suggestions that may contain the same folder.
    draw(); board.merge={bytes:2e9}; board.missing=100e9;
    assert(goalCard().includes(fmt(100e9-fixture.stacks.gain)));
    board.recovery={stacks:9.4*g,stackID:'st_b',total:9.4*g};
    assert.equal(freeable().total,9.4*g);
    assert.equal(nextSource(cleanupRows(),freeable()).id,'st_b');
    assert(clearHead().includes('Fassungen von Pendel') && !clearHead().includes('Prüfläufe von Nordlicht'));
    board.recovery.stackID='offscreen';
    assert.equal(nextSource(cleanupRows(),freeable()).source,'stacks');
    assert.equal(nextSource(cleanupRows(),freeable()).id,undefined);
    board.stacks.rulesLost=true;
    assert.equal(freeable().total,0);
    board.recovery=undefined;
    board.stacks=undefined; board.merge=undefined; assert.equal(stackPanel(),''); assert.equal(stackLine(),'');
  }`.replaceAll('day0','86400'), context);
}
