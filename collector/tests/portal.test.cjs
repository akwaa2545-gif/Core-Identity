'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const {isPortal,classify,stateRoot,waitForPortal,inspectPage,openPortal} = require('../portal.cjs');
const {createSettings} = require('../settings.cjs');
const settings=createSettings({BigFixHost:'bigfix.corp.example.org',ComputerPrefix:'Site2'});
const {reportUrl}=settings;

test('only trust the configured report host over TLS', () => {
  assert.ok(isPortal(reportUrl,settings));
  assert.equal(new URL(reportUrl).searchParams.get('searchField'), 'Site2');
  for (const url of ['not a URL','about:blank','http://bigfix.corp.example.org/trc/', 'https://bigfix.corp.example.org.example.net/trc/',
    'https://bigfix.corp.example.org:9443/trc/', 'https://bigfix.corp.example.org/other',
    'https://someone@bigfix.corp.example.org/trc/','https://bigfix.example.org/trc/']) {
    assert.equal(isPortal(url,settings), false);
  }
  assert.equal(stateRoot,require('node:path').resolve(__dirname,'../state'));
});
test('never treats a redirect, a login form or empty report as inventory', () => {
  const status=data=>classify(data,settings);
  assert.equal(status({url:'https://login.example.org/',text:'', login:false}), 'SignInRequired');
  assert.equal(status({url:reportUrl, text:'Computer Name',login:true}), 'SignInRequired');
  assert.equal(status({url:reportUrl, text:'Session expired',login:false}), 'SignInRequired');
  assert.equal(status({url:reportUrl, text:'No targets', login:false}), 'ReportUnavailable');
  assert.equal(status({url:reportUrl, text:'Computer Name Logged On User IP Addresses', login:false}), 'ReportUnavailable');
  assert.equal(status({url:reportUrl, text:'Computer Name Logged On User IP Addresses', rows:5, login:false}), 'Report');
});
test('wait through login and a late frame without typing any credentials',async()=>{
  const states=['SignInRequired','ReportUnavailable','Report'];
  const result=await waitForPortal({isClosed:()=>false},1000,settings,async()=>({status:states.shift()}),async()=>{});
  assert.equal(result.status,'Report');
  const last=await waitForPortal({isClosed:()=>false},0,settings,async()=>({status:'SignInRequired'}),async()=>{});
  assert.equal(last.status,'SignInRequired');
  await assert.rejects(()=>waitForPortal({isClosed:()=>true},1000,settings),/Closed/);
});
test('skip external or detached frames but surface other inspection errors',async()=>{
  const external={url:()=>'https://login.example.org/',evaluate:()=>assert.fail('external frame inspected')};
  const failing=(message,detached=false)=>({
    url:()=>reportUrl,isDetached:()=>detached,evaluate:async()=>{throw Error(message);}
  });
  const inspect=frame=>inspectPage({url:()=>reportUrl,frames:()=>[external,frame]},settings);
  for(const frame of [failing('detached',true),failing('Execution context was destroyed')]){
    const report=await inspect(frame);
    assert.equal(report.status,'ReportUnavailable');
    assert.deepEqual(report.views,[]);
  }
  await assert.rejects(()=>inspect(failing('Unexpected failure')),/Unexpected failure/);
  const redirected=await inspectPage({url:external.url,frames:()=>[external]},settings);
  assert.equal(redirected.scope,'ExternalSignIn');
  assert.equal(redirected.status,'SignInRequired');
});
test('only actual rows matching the configured prefix count toward report readiness',async()=>{
  const inspect=async names=>{
    const rows=['COMPUTER NAME',...names].map(innerText=>({cells:[{innerText}]}));
    const frame={url:()=>reportUrl,evaluate:async (cb,arg)=>{
      global.document={body:{innerText:'Search Site2 Computer Name IP Address'},querySelectorAll:()=>[{rows}],querySelector:()=>null};
      try {return cb(arg);} finally{delete global.document;}
    }};
    return inspectPage({frames:()=>[frame],url:()=>reportUrl},settings);
  };
  for(const names of [[],['OTHER-001']]){
    assert.equal((await inspect(names)).status,'ReportUnavailable');
  }
  assert.equal((await inspect(['Site2'])).status,'Report');
  const state=await inspect(['sITE2-001','OTHER-001']);
  assert.equal(state.status,'Report');
  assert.equal(state.views[0].matchingRows,1);
});
test('a different authenticated query must navigate to the configured report',async()=>{
  let current=reportUrl.replace('Site2','OLD');
  const page={isClosed:()=>false,url:()=>current,goto:async url=>{current=url;}};
  const read=async()=>({status:current===reportUrl?'Report':'ReportUnavailable',views:[{home:true}]});
  const report=await waitForPortal(page,250,settings,read,async()=>{throw Error('Missing navigation');});
  assert.equal(report.status,'Report');
  assert.equal(current,reportUrl);
});
test('the read-only browser closes even if extraction fails',async t=>{
  let closed=0;
  const rows=[['COMPUTER NAME▲','IP ADDRESS LIST'],['SITE2-001','192.0.2.1']].map(row=>({cells:row.map(innerText=>({innerText}))}));
  const page={
    setDefaultTimeout:()=>{},isClosed:()=>false,url:()=>reportUrl,
    goto:async url=>assert.equal(url,settings.base+'/trc/'),frames:()=>[page],evaluate:async (fn,arg)=>{
      global.document={body:{innerText:'Computer Name IP Address'},querySelectorAll:()=>[{rows}],querySelector:()=>null};
      try{return fn(arg);}finally{delete global.document;}
    }
  };
  t.mock.method(require('playwright-core').chromium,'launchPersistentContext', async (profile,options)=>{
    assert.equal(options.acceptDownloads,false);
    assert.equal(options.headless,true);
    assert.equal(options.chromiumSandbox,true);
    return {pages:()=>[page],close:async()=>{closed++;}};
  });
  await assert.rejects(()=>openPortal(false,async()=>{throw Error('bad snapshot');},settings),/bad snapshot/);
  assert.equal(closed,1);
  const result=await openPortal(false,async(p,s)=>{
    assert.equal(p,page);
    assert.equal(s,settings);
    return {status:'Validated'};
  },settings);
  assert.equal(result.status,'Validated');
  assert.equal(closed,2);
});
test('status file omits page content, account data and URL arguments',t=>{
  const fs=require('node:fs');
  let record;
  t.mock.method(fs,'mkdirSync',()=>{});
  t.mock.method(fs,'writeFileSync',(path,body)=>{record=JSON.parse(body);});
  t.mock.method(fs,'renameSync',()=>{});
  require('../portal.cjs').saveStatus({
    status:'Report',views:[{heading:'Fake User'}],url:'https://example.invalid/?secret=redacted'
  });
  assert.deepEqual(Object.keys(record).sort(),['at','status']);
  assert.equal(record.status,'Report');
});
