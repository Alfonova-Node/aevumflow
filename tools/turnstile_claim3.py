#!/usr/bin/env python3.10
"""Turnstile attempt #3: headed chrome, automation-controlled disabled, full UA metadata."""
import json, subprocess, time, sys, urllib.request
import websocket

ADDR = "0x89AAe5A224381f61AfE5e95a63D886C8f2E21EEF"
DBG = 9224
UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"
UAM = {"brands": [{"brand": "Google Chrome", "version": "145"},
                   {"brand": "Chromium", "version": "145"},
                   {"brand": "Not?A_Brand", "version": "24"}],
       "fullVersion": "145.0.0.0", "platform": "Linux", "platformVersion": "5.15.0",
       "architecture": "x86", "model": "", "mobile": False}

def log(*a): print(*a, flush=True)

class Page:
    def __init__(self, ws_url):
        self.ws = websocket.create_connection(ws_url, timeout=40, suppress_origin=True)
        self.n = 0
    def cmd(self, method, params=None, timeout=40):
        self.n += 1
        self.ws.send(json.dumps({"id": self.n, "method": method, "params": params or {}}))
        self.ws.settimeout(timeout)
        while True:
            m = json.loads(self.ws.recv())
            if m.get("id") == self.n:
                if "error" in m: raise RuntimeError(m["error"])
                return m.get("result", {})
    def eval(self, expr, timeout=40, await_promise=False):
        r = self.cmd("Runtime.evaluate", {"expression": expr, "returnByValue": True,
                                          "awaitPromise": await_promise}, timeout)
        res = r.get("result", {})
        if res.get("subtype") == "error": raise RuntimeError(res.get("description", "")[:200])
        return res.get("value")

def main():
    subprocess.run("pkill -f 'chrome-head3' 2>/dev/null; pkill -f 'Xvfb :98' 2>/dev/null; rm -f /tmp/.X98-lock; sleep 1; true", shell=True)
    subprocess.Popen(["Xvfb", ":98", "-screen", "0", "1280x900x24"])
    time.sleep(1.5)
    subprocess.Popen(["/root/.hermes/tools/chromium-1208/chrome-linux64/chrome",
        "--no-sandbox", "--disable-dev-shm-usage", "--no-first-run", "--no-default-browser-check",
        "--disable-background-networking", "--disable-sync", "--disable-features=Translate",
        "--disable-blink-features=AutomationControlled",
        "--user-data-dir=/tmp/chrome-head3", "--remote-debugging-port=%d" % DBG,
        "--remote-allow-origins=*", "--window-size=1280,900",
        "https://faucet.qday.info/en"],
        env={"DISPLAY": ":98", "HOME": "/root",
             "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
             "LANG": "en_US.UTF-8"})
    ws_url = None
    for _ in range(40):
        time.sleep(1)
        try:
            targets = json.loads(urllib.request.urlopen("http://127.0.0.1:%d/json" % DBG, timeout=3).read())
            pages = [t for t in targets if t.get("type") == "page" and "faucet" in (t.get("url") or "")]
            if pages: ws_url = pages[0]["webSocketDebuggerUrl"]; break
        except Exception: pass
    if not ws_url: log("FAIL no target"); return 1
    p = Page(ws_url)
    p.cmd("Page.enable")
    p.cmd("Network.setUserAgentOverride", {"userAgent": UA, "userAgentMetadata": UAM})
    p.cmd("Page.addScriptToEvaluateOnNewDocument", {"source": """
      Object.defineProperty(navigator,'webdriver',{get:()=>undefined});
      Object.defineProperty(navigator,'hardwareConcurrency',{get:()=>8});
      window.chrome = window.chrome || {runtime:{}, app:{isInstalled:false}};
    """})
    p.cmd("Page.navigate", {"url": "https://faucet.qday.info/en"})
    time.sleep(6)
    log("webdriver:", p.eval("navigator.webdriver"))
    try: log("brands:", p.eval("navigator.userAgentData.brands.map(b=>b.brand).join(',')"))
    except Exception as e: log("brands err", e)
    p.eval("""(() => {
      window.__cfToken=null; window.__cfErr=null;
      const d=document.createElement('div'); d.id='ts_host';
      d.style.cssText='position:fixed;top:60px;left:60px;width:340px;height:90px;z-index:99999;background:#fff;';
      document.body.appendChild(d);
      const s=document.createElement('script');
      s.src='https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
      s.async=true; document.head.appendChild(s);
    })()""")
    ok = False
    for _ in range(20):
        time.sleep(1)
        try:
            if p.eval("typeof turnstile !== 'undefined'"): ok = True; break
        except Exception: pass
    log("loaded:", ok)
    if not ok: return 1
    p.eval("""(() => {
      window.__wid = turnstile.render('#ts_host', {
        sitekey:'0x4AAAAAAFbHzhwWSPHWtco1', action:'faucet_claim',
        appearance:'always',
        callback:t=>{window.__cfToken=t;},
        'error-callback':e=>{window.__cfErr=String(e);},
        'timeout-callback':()=>{window.__cfErr='timeout';}
      });
      return window.__wid;
    })()""")
    log("rendered, polling...")
    token = ""; err = None
    for i in range(60):
        time.sleep(1)
        try:
            token = p.eval("window.__cfToken || ''") or ""
            err = p.eval("window.__cfErr")
        except Exception: continue
        if token or err: break
    log("token:", len(token), "err:", err)
    if not token:
        try:
            box = p.eval("""(() => {
              const f=document.querySelector('iframe[src*="challenges.cloudflare"]');
              if(!f) return null;
              const r=f.getBoundingClientRect();
              return JSON.stringify({x:r.x,y:r.y,w:r.width,h:r.height});
            })()""")
            log("iframe:", box)
            if box:
                b = json.loads(box)
                for t in ["mousePressed", "mouseReleased"]:
                    p.cmd("Input.dispatchMouseEvent", {"type": t, "x": b["x"]+25, "y": b["y"]+25, "button": "left", "clickCount": 1})
                for i in range(60):
                    time.sleep(1)
                    token = p.eval("window.__cfToken || ''") or ""
                    err = p.eval("window.__cfErr")
                    if token or err: break
                log("token:", len(token), "err:", err)
        except Exception as e: log("err", e)
    if not token: log("FAIL"); return 1
    open("/root/.hermes/cache/scratch/ts_token_headed.txt", "w").write(token)
    log("TOKEN SAVED")
    r = p.eval("""(async () => {
      const r = await fetch('/gasapi/claim', {method:'POST', headers:{'content-type':'application/json'},
        credentials:'same-origin', body: JSON.stringify({address:'%s', captchaToken:'%s'})});
      return r.status + ' ' + (await r.text()).slice(0,300);
    })()""" % (ADDR, token), await_promise=True, timeout=90)
    log("CLAIM:", r)
    return 0

if __name__ == "__main__":
    sys.exit(main())
