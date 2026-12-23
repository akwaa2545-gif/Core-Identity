'use strict';
const {isIP} = require('node:net');
const {openPortal,isPortal} = require('./portal.cjs');

const fields=['HARDWARE KEY','COMPUTER NAME','IP ADDRESS LIST','LAST UPDATE','LOGGED USER NAME'];
const failures=new Set(['InvalidConfiguration','InvalidTime','UnexpectedReport','PartialReport','InvalidColumns','InvalidRow','InvalidAddress','InvalidHardwareKey']);

// This BigFix instance displays UTC timestamps without an offset. Never parse
// them in the Windows server's local time zone.
function parseReportTime(input) {
  const match=/^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d)(?:\.(\d{1,3}))?$/.exec(input);
  if(!match || input.startsWith('0000-')) throw Error('InvalidTime');
  const iso=match[1]+'T'+match[2]+'.'+(match[3]||'0').padEnd(3,'0')+'Z';
  const ms=Date.parse(iso);
  if (!Number.isFinite(ms) || new Date(ms).toISOString()!==iso) throw Error('InvalidTime');
  return ms;
}

function parseSnapshot({summary,headers,rows},{computerPrefix}) {
  const range=/\bentries\s*:\s*([\d,]+)\.?\s*(?:displaying|showing)?\s*rows\s+([\d,]+)\s+to\s+([\d,]+)/i.exec(summary);
  const [total,first,last]=(range||[]).slice(1).map(v=>Number(v.replaceAll(',','')));
  if(!total || total!==rows.length || first!==1 || last!==total) throw Error('PartialReport');
  const positions=fields.map(field=>{
    const hits=headers.map((h,i)=>h.replace(/[^a-z ]/gi,'').trim().toUpperCase()===field?i:-1).filter(i=>i>=0);
    if(hits.length!==1) throw Error('InvalidColumns');
    return hits[0];
  });
  const keys=new Set();
  const computerName=new RegExp('^'+computerPrefix+'[a-z0-9_.-]*$','i');
  return rows.map(row=>{
    if(row.length!==headers.length) throw Error('InvalidRow');
    const [key,computer,list,date,login]=positions.map(i=>row[i].trim());
    if(!key || keys.has(key.toUpperCase())) throw Error('InvalidHardwareKey');
    keys.add(key.toUpperCase());
    if(!computerName.test(computer)) throw Error('InvalidRow');
    const ips=list ? list.split(';').map(ip=>ip.trim()):[];
    if(!ips.every(ip=>isIP(ip)>0)) throw Error('InvalidAddress');
    return {HardwareKey:key,ComputerName:computer,ReportedLogin:login||null,
      Addresses:ips,ReportedMs:parseReportTime(date)};
  });
}

async function extractReport(page,settings) {
  const url=new URL(page.url());
  if(!isPortal(url.href,settings) || url.href!==settings.reportUrl)
    throw Error('UnexpectedReport');
  const snapshot=await page.evaluate(()=>{
    const cells=r=>[...r.cells].map(c=>c.innerText.trim());
    const grids=[...document.querySelectorAll('table')].filter(t=>t.rows.length>1 &&
      cells(t.rows[0]).some(h=>/^COMPUTER NAME/i.test(h)));
    if(grids.length!==1) return null;
    const [headers,...rows]=[...grids[0].rows].map(cells);
    return {url:document.URL,summary:document.body.innerText.slice(0,2400),headers,rows};
  });
  if(!snapshot || snapshot.url!==settings.reportUrl) throw Error('UnexpectedReport');
  return {status:'Validated',records:parseSnapshot(snapshot,settings),collectedMs:Date.now()};
}

async function main(){
  const result=await openPortal(false, extractReport).catch(e=>({
    status: failures.has(e.message)?e.message:'BrowserError'
  }));
  if(result.status!=='Validated'){
    process.stdout.write(JSON.stringify({status:result.status}));
    process.exitCode=2;
    return;
  }
  // Sync.ps1 consumes this process's stdout in memory. Refuse consoles and ordinary files.
  if(process.stdout.isTTY || require('node:fs').fstatSync(1).isFile()) throw Error('PipeRequired');
  process.stdout.write(JSON.stringify(result));
}
if(require.main===module) main().catch(()=>{process.exitCode=1;});
module.exports={parseSnapshot,extractReport};
