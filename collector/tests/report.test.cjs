'use strict';
const {test}=require('node:test');
const assert=require('node:assert/strict');
const {parseSnapshot,extractReport}=require('../report.cjs');
const {createSettings}=require('../settings.cjs');
const settings=createSettings({BigFixHost:'reports.corp.example.org',ComputerPrefix:'Lab3'});
const {reportUrl}=settings;
const source=()=>({
  summary:'Total entries: 2. Displaying rows 1 to 2.',
  headers:['ALL','HARDWARE KEY','MANUFACTURER','MODEL','SERIAL NO','COMPUTER NAME','IP ADDRESS LIST','LAST UPDATE','LOGGED USER NAME'],
  rows:[
    ['', '000001','','','','LAB3-01','192.0.2.1;2001:db8::2','2001-01-01 12:00:00','demo.user'],
    ['', 'demo-02','','','','lab3-L2','','2001-01-01 11:00:00.123','']
  ]
});
test('extract a complete snapshot with text hardware keys and case-insensitive prefix matching',()=>{
  const report=source();
  const rows=parseSnapshot(report,settings);
  assert.deepEqual(rows[0],{HardwareKey:'000001',ComputerName:'LAB3-01',ReportedLogin:'demo.user',
    Addresses:['192.0.2.1','2001:db8::2'],ReportedMs:Date.parse('2001-01-01T12:00:00Z')});
  assert.equal(rows[1].ReportedLogin,null);
  assert.deepEqual(rows[1].Addresses,[]);
  assert.equal(rows[1].ReportedMs,Date.parse('2001-01-01T11:00:00.123Z'));
  const other=createSettings({BigFixHost:'reports.corp.example.org',ComputerPrefix:'Lab4'});
  assert.throws(()=>parseSnapshot(report,other),/InvalidRow/);
});
test('no SQL payload for incomplete, duplicated, out-of-scope or malformed results',()=>{
  for(const change of [
    r=>r.rows.pop(),r=>r.headers.splice(1,1),r=>r.rows[0].splice(2,1),
    r=>r.rows[0][1]='DEMO-02',r=>r.rows[0][1]='',r=>r.rows[0][5]='OTHER',r=>r.rows[1][5]='LAB2-01',
    r=>r.rows[0][7]='2001-02-31 11:11:11',r=>r.rows[1][7]='',r=>r.rows[1][7]='0000-01-01 00:00:00',
    r=>r.summary='entries: 22. Displaying rows 1 to 2.', r=>r.summary='rows 1 to 2',
    r=>r.summary='entries: 2. Displaying rows 2 to 3.', r=>r.rows[0][6]='192.0.2',
    r=>r.headers[8]='COMPUTER NAME',r=>r.rows.splice(0)
  ]) {
    const r=source(); change(r); assert.throws(()=>parseSnapshot(r,settings));
  }
});
test('never read a report on an identity provider or an unexpected search',async()=>{
  for (const url of ['https://login.example.org/', settings.base+'/trc/home.do',
    reportUrl+'&searchField=OTHER',reportUrl.replace('Lab3','OTHER'),reportUrl.replace('reports.','untrusted.')]) {
    await assert.rejects(()=>extractReport({url:()=>url},settings),/UnexpectedReport/);
  }
});
test('reject missing data and redirects during extraction',async()=>{
  for(const snapshot of [null,{...source(),url:reportUrl.replace('Lab3','OTHER')}]){
    const page={url:()=>reportUrl,evaluate:async()=>snapshot};
    await assert.rejects(()=>extractReport(page,settings),/UnexpectedReport/);
  }
});
test('DOM extraction ignores unrelated tables and handles header decorations',async()=>{
  const r=source();
  r.headers[1]+='▲';
  global.document={URL:reportUrl,body:{innerText:r.summary},querySelectorAll:()=>[{rows:[]},{rows:[r.headers,...r.rows].map(cells=>({cells:cells.map(innerText=>({innerText}))}))}]};
  try{
    const report=await extractReport({url:()=>reportUrl,evaluate:async fn=>fn()},settings);
    assert.equal(report.status,'Validated');
    assert.equal(report.records.length,2);
  } finally{delete global.document;}
});
