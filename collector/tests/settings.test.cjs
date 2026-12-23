'use strict';
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawnSync} = require('node:child_process');
const {createSettings,loadSettings} = require('../settings.cjs');

const config = {BigFixHost:'Console.Corp.Example.Org',ComputerPrefix:'Ot7'};

test('load UTF-8 settings beside the collector, with or without a BOM',t=>{
  for(const bom of ['', '\uFEFF']){
    const read=t.mock.method(fs,'readFileSync',(file,encoding)=>{
      assert.equal(file,path.resolve(__dirname,'../config.local.json'));
      assert.equal(encoding,'utf8');
      return bom+JSON.stringify({...config,DomainFqdn:'corp.example.org',SqlHost:'sql.example.org'});
    });
    const settings=loadSettings();
    assert.equal(settings.base,'https://console.corp.example.org');
    assert.equal(settings.reportUrl,settings.base+'/trc/trcSearch.do?search=TARGETS&searchField=Ot7');
    assert.equal(settings.computerPrefix,'Ot7');
    assert.equal(settings.SqlHost,undefined);
    read.mock.restore();
  }
});

test('only accept bare, multi-label DNS names, preserving valid length boundaries',()=>{
  const maximum=['a'.repeat(63),'b'.repeat(63),'c'.repeat(63),'d'.repeat(61)].join('.');
  assert.equal(createSettings({...config,BigFixHost:maximum}).base,'https://'+maximum);
  for(const host of [null,undefined,0,['console.example.org'],'','console','host:443','example.org:443',
    'https://example.org','example.org/trc','host@example.org','example.org#x','example.org?x',
    'example.org\n','example.org ','.example.org','bad..org','é.example.org','host-.org','-host.org',
    'host_name.org','127.0.0.1','0x7f.1','[::1]','a'.repeat(64)+'.org',maximum+'e']){
    assert.throws(()=>createSettings({...config,BigFixHost:host}),/^Error: InvalidConfiguration$/);
  }
});

test('require exact setting names and 1 to 32 ASCII alphanumeric prefix characters',()=>{
  for(const prefix of ['Z','8','a'.repeat(32)]){
    assert.equal(createSettings({...config,ComputerPrefix:prefix}).computerPrefix,prefix);
  }
  for(const prefix of [null,undefined,23,['LAB'],'','a'.repeat(33),'*','é','a.','b_','a-','a\n','b&x=1']){
    assert.throws(()=>createSettings({...config,ComputerPrefix:prefix}),/^Error: InvalidConfiguration$/);
  }
  for(const value of [null,[],{}, {bigfixhost:'console.example.org',computerprefix:'OBJ'}]){
    assert.throws(()=>createSettings(value),/^Error: InvalidConfiguration$/);
  }
});

test('malformed JSON returns a fixed error without leaking file contents',t=>{
  t.mock.method(fs,'readFileSync',()=>'{private invalid data');
  assert.throws(loadSettings,/^Error: InvalidConfiguration$/);
});

test('CLIs without a local config fail before loading browser code',t=>{
  const dir=fs.mkdtempSync(path.join(os.tmpdir(),'collector-test-'));
  t.after(()=>fs.rmSync(dir,{recursive:true,force:true}));
  for(const file of ['portal.cjs','report.cjs','settings.cjs']){
    fs.copyFileSync(path.resolve(__dirname,'..',file),path.join(dir,file));
  }
  const run=file=>spawnSync(process.execPath,[path.join(dir,file)],{encoding:'utf8',timeout:5000});
  const portal=run('portal.cjs');
  assert.equal(portal.status,1);
  assert.match(portal.stderr,/config\.local\.json/);
  const state=JSON.parse(fs.readFileSync(path.join(dir,'state','portal-status.json'),'utf8'));
  assert.equal(state.status,'InvalidConfiguration');
  const report=run('report.cjs');
  assert.equal(report.status,2);
  assert.deepEqual(JSON.parse(report.stdout),{status:'InvalidConfiguration'});
});
