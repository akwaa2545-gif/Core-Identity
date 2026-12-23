'use strict';
const fs = require('node:fs');
const path = require('node:path');

const dnsLabel = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/i;

function validHost(host) {
  if (typeof host !== 'string' || host.length > 253) return false;
  const labels = host.split('.');
  if (labels.length < 2 || !labels.every(label=>dnsLabel.test(label))) return false;
  // Numeric suffixes may be interpreted as IPv4 literals by the URL parser.
  if (/^(?:\d+|0x[\da-f]*)$/i.test(labels.at(-1))) return false;
  const base = 'https://' + host;
  return URL.canParse(base) && new URL(base).hostname === host.toLowerCase();
}

function createSettings(config) {
  const host = config?.BigFixHost;
  const computerPrefix = config?.ComputerPrefix;
  if (!validHost(host) || typeof computerPrefix !== 'string' || !/^[a-z0-9]{1,32}$/i.test(computerPrefix)) {
    throw Error('InvalidConfiguration');
  }
  const base = 'https://' + host.toLowerCase();
  const reportUrl = base + '/trc/trcSearch.do?search=TARGETS&searchField=' + computerPrefix;
  return Object.freeze({base,reportUrl,computerPrefix});
}

function loadSettings() {
  let config;
  try {
    const text = fs.readFileSync(path.join(__dirname,'config.local.json'),'utf8');
    config = JSON.parse(text.replace(/^\uFEFF/,''));
  } catch {
    // JSON parse errors can include snippets from the private config file.
    throw Error('InvalidConfiguration');
  }
  return createSettings(config);
}

module.exports = {createSettings,loadSettings};
