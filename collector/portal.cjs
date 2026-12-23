'use strict';
const path = require('node:path');
const fs = require('node:fs');
const {loadSettings} = require('./settings.cjs');

const stateRoot = path.resolve(__dirname,path.basename(__dirname)==='app'?'..':'.','state');

function isPortal(value,{base}) {
  let url;
  try { url = new URL(value); } catch { return false; }
  return url?.origin === base && url.pathname.startsWith('/trc/') && !url.username && !url.password;
}

function classify({url,text,login,rows},settings) {
  if (!isPortal(url,settings) || login || /session (?:has )?expired|please log in/i.test(text)) return 'SignInRequired';
  if (rows>0 && /computer\s*name/i.test(text) && /IP\s*Address/i.test(text)) return 'Report';
  return 'ReportUnavailable';
}

async function inspectPage(page,settings) {
  const views = [];
  for (const frame of page.frames().filter(f => isPortal(f.url(),settings))) {
    const meta = await frame.evaluate(prefix => {
      const computer = new RegExp('^'+prefix+'[a-z0-9_.-]*$','i');
      const body = document.body?.innerText || '';
      const grid=[...document.querySelectorAll('table')].find(t=>
        [...t.rows[0]?.cells||[]].some(c=>/^computer name/i.test(c.innerText.trim())));
      const rows=[...grid?.rows||[]].slice(1);
      return {login:!!document.querySelector('input[type=password]'),
        hasTable:!!grid && /IP\s*Address/i.test(body),
        home:/search targets|all targets|my targets|log out|logout/i.test(body) || !!document.querySelector('input[name=searchField]'),
        expired:/session (?:has )?expired|please log in/i.test(body),
        matchingRows:rows.filter(r=>[...r.cells].some(c=>computer.test(c.innerText.trim()))).length};
    },settings.computerPrefix).catch(error=>{
      if (frame.isDetached() || /context was destroyed/i.test(error.message)) return null;
      throw error;
    });
    if (meta) views.push(meta);
  }
  const status = classify({url:page.url(),login:views.some(x=>x.login||x.expired),
    rows:page.url()===settings.reportUrl && views.some(x=>x.hasTable && x.matchingRows>0)?1:0,
    text:views.some(x=>x.hasTable)?'Computer Name IP Address':''},settings);
  return {status,scope:isPortal(page.url(),settings)?'BigFix':'ExternalSignIn',views};
}

async function waitForPortal(page,timeout,settings,inspect=inspectPage,pause=ms=>page.waitForTimeout(ms)) {
  const end=Date.now()+timeout;
  let report;
  let moved=false;
  do {
    if (page.isClosed()) throw Error('Closed');
    report=await inspect(page,settings);
    if (report.status==='Report' || Date.now()>=end) return report;
    if (report.status==='ReportUnavailable' && report.views?.some(x=>x.home) && !moved &&
        isPortal(page.url(),settings) && page.url()!==settings.reportUrl) {
      moved=true;
      await page.goto(settings.reportUrl,{waitUntil:'load',timeout:60000});
    } else await pause(1200);
  } while (Date.now()<end);
  return report;
}

async function openPortal(interactive,consume,settings=loadSettings()) {
  const {chromium} = require('playwright-core');
  const profile = path.join(stateRoot,'edge');
  const context = await chromium.launchPersistentContext(profile, {
    channel:'msedge',headless:!interactive,chromiumSandbox:true,acceptDownloads:false,
    viewport:{width:1220,height:750},timeout:45000
  });
  try {
    const page = context.pages()[0] || await context.newPage();
    page.setDefaultTimeout(30000);
    await page.goto(settings.base + '/trc/',{waitUntil:'domcontentloaded',timeout:60000});
    const state=await waitForPortal(page,interactive?600000:50000,settings,async p=>{
      const info=await inspectPage(p,settings);
      if(interactive) saveStatus(info);
      return info;
    });
    return state.status==='Report'?await consume(page,settings):state;
  } finally {
    await context.close();
  }
}

function saveStatus(data) {
  const file = path.join(stateRoot,'portal-status.json');
  fs.mkdirSync(stateRoot,{recursive:true});
  const tmp=file+'.'+process.pid+'.tmp';
  fs.writeFileSync(tmp,JSON.stringify({status:data.status,at:new Date().toISOString()}));
  fs.renameSync(tmp,file);
}

if (require.main === module) {
  const interactive = process.argv.includes('--signin');
  saveStatus({status:interactive?'WaitingForSignIn':'Inspecting'});
  openPortal(interactive,inspectPage).then(report=>{
    saveStatus(report);
    if(report.status!=='Report')process.exitCode=2;
  }).catch(error=>{
    if (error.message==='InvalidConfiguration') {
      console.error('Set BigFixHost and ComputerPrefix in config.local.json beside portal.cjs.');
      saveStatus({status:'InvalidConfiguration'});
    } else {
      saveStatus({status:error.name==='TimeoutError'?'TimedOut':'BrowserError'});
    }
    process.exitCode=1;
  });
}
module.exports={isPortal,classify,inspectPage,openPortal,stateRoot,saveStatus,waitForPortal};
