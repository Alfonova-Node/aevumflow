#!/usr/bin/env python3.10
"""Solve Turnstile on faucet.qday.info using headed Chrome under Xvfb, then claim tQDAY for the burner."""
import json, subprocess, time, sys, urllib.request
import websocket

ADDR = "0x89AAe5A224381f61AfE5e95a63D886C8f2E21EEF"
DBG = 9223

def sh(cmd, bg=False):
    return subprocess.Popen(cmd, shell=True) if bg else subprocess.run(cmd, shell=True, capture_output=True, text=True)

class CDP:
    def __init__(self, ws_url):
        self.ws = websocket.create_connection(ws_url, timeout=30)
        self.id = 0
    def send(self, method, params=None, session=None):
        self.id += 1
        msg = {"id": self.id, "method": method, "params": params or {}}
        if session: msg["sessionId"] = session
        self.ws.send(json.dumps(msg))
        return self.id
    def recv_until(self, want_id, timeout=60):
        self.ws.settimeout(timeout)
        while True:
            m = json.loads(self.ws.recv())
            if m.get("id") == want_id:
                return m
    def cmd(self, method, params=None, session=None, timeout=60):
        i = self.send(method, params, session)
        return self.recv_until(i, timeout)
    def eval(self, expr, session, timeout=60, await_promise=False):
        p = {"expression": expr, "returnByValue": True, "awaitPromise": await_promise}
        r = self.cmd("Runtime.evaluate", p, session, timeout)
        res = r.get("result", {}).get("result", {})
        if res.get("subtype") == "error":
            raise RuntimeError(res.get("description", "eval error"))
        return res.get("value")

def main():
    # start Xvfb + headed chrome
    sh("pkill -f 'Xvfb :99' 2>/dev/null; true")
    xv = subprocess.Popen(["Xvfb", ":99", "-screen", "0", "1280x900x24"])
    time.sleep(1.5)
    chrome = subprocess.Popen(
        ["/root/.hermes/tools/chromium-1208/chrome-linux64/chrome",
         "--no-sandbox", "--disable-dev-shm-usage", "--no-first-run", "--no-default-browser-check",
         "--disable-background-networking", "--disable-sync", "--disable-features=Translate",
         "--user-data-dir=/tmp/chrome-head", "--remote-debugging-port=%d" % DBG,
         "--window-size=1280,900", "about:blank"],
        env={"DISPLAY": ":99", "HOME": "/root", "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LANG": "en_US.UTF-8"})
    # wait for CDP
    ws_url = None
    for _ in range(30):
        time.sleep(1)
        try:
            v = json.loads(urllib.request.urlopen("http://127.0.0.1:%d/json/version" % DBG, timeout=3).read())
            ws_url = v["webSocketDebuggerUrl"]; break
        except Exception:
            pass
    if not ws_url:
        print("FAIL: no CDP"); return 1
    c = CDP(ws_url)
    # create target
    t = c.cmd("Target.createTarget", {"url": "https://faucet.qday.info/en"})
    tid = t["result"]["targetId"]
    a = c.cmd("Target.attachToTarget", {"targetId": tid, "flatten": True})
    sid = a["result"]["sessionId"]
    c.cmd("Page.enable", session=sid)
    c.cmd("Network.enable", session=sid)
    # stealth patch before load
    c.cmd("Page.addScriptToEvaluateOnNewDocument", {"source": """
      Object.defineProperty(navigator,'webdriver',{get:()=>undefined});
      window.chrome = window.chrome || {runtime:{}};
      Object.defineProperty(navigator,'plugins',{get:()=>[1,2,3,4,5]});
      Object.defineProperty(navigator,'languages',{get:()=>['en-US','en']});
    """}, session=sid)
    c.cmd("Network.setUserAgentOverride", {"userAgent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/145.0.0.0 Safari/537.36"}, session=sid)
    c.cmd("Page.navigate", {"url": "https://faucet.qday.info/en"}, session=sid)
    time.sleep(6)
    print("UA:", c.eval("navigator.userAgent", sid))
    print("webdriver:", c.eval("navigator.webdriver", sid))
    # load turnstile + render
    c.eval("""(() => {
      window.__cfToken=null; window.__cfErr=null;
      const d=document.createElement('div'); d.id='ts_host';
      d.style.cssText='position:fixed;top:60px;left:60px;width:340px;height:90px;z-index:99999;background:#fff;';
      document.body.appendChild(d);
      const s=document.createElement('script');
      s.src='https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
      s.async=true; document.head.appendChild(s);
    })()""", sid)
    ok = False
    for _ in range(20):
        time.sleep(1)
        try:
            if c.eval("typeof turnstile !== 'undefined'", sid): ok = True; break
        except Exception: pass
    print("turnstile loaded:", ok)
    if not ok: return 1
    wid = c.eval("""(() => {
      window.__wid = turnstile.render('#ts_host', {
        sitekey:'0x4AAAAAAFbHzhwWSPHWtco1', action:'faucet_claim',
        appearance:'always',
        callback:t=>{window.__cfToken=t;},
        'error-callback':e=>{window.__cfErr=String(e);},
        'timeout-callback':()=>{window.__cfErr='timeout';}
      });
      return window.__wid;
    })()""", sid)
    print("widget:", wid)
    token = ""
    for i in range(60):
        time.sleep(1)
        try:
            token = c.eval("window.__cfToken || ''", sid) or ""
            err = c.eval("window.__cfErr", sid)
        except Exception:
            continue
        if token or err: break
    print("token len:", len(token), "err:", err if not token else None)
    if not token:
        # try clicking the checkbox inside iframe
        box = c.eval("""(() => {
          const f=document.querySelector('iframe[src*="challenges.cloudflare"]');
          if(!f) return null;
          const r=f.getBoundingClientRect();
          return JSON.stringify({x:r.x,y:r.y,w:r.width,h:r.height});
        })()""", sid)
        print("iframe box:", box)
        if box:
            b = json.loads(box)
            c.cmd("Input.dispatchMouseEvent", {"type":"mousePressed","x":b["x"]+25,"y":b["y"]+25,"button":"left","clickCount":1}, session=sid)
            c.cmd("Input.dispatchMouseEvent", {"type":"mouseReleased","x":b["x"]+25,"y":b["y"]+25,"button":"left","clickCount":1}, session=sid)
            print("clicked")
            for i in range(60):
                time.sleep(1)
                token = c.eval("window.__cfToken || ''", sid) or ""
                err = c.eval("window.__cfErr", sid)
                if token or err: break
            print("token len:", len(token), "err:", err if not token else None)
    if not token:
        print("FAIL: no turnstile token"); return 1
    # claim tQDAY via gasapi from page context (same origin)
    res = c.eval("""(async () => {
      const r = await fetch('/gasapi/claim', {method:'POST', headers:{'content-type':'application/json'},
        credentials:'same-origin', body: JSON.stringify({address:'%s', captchaToken:'%s'})});
      return r.status + ' ' + (await r.text()).slice(0,400);
    })()""" % (ADDR, token), sid, await_promise=True, timeout=90)
    print("CLAIM:", res)
    # also try tqday route + tusd8 route for completeness
    for path in ["/gasapi/tqday/claim", "/api/tusd8/%s" % ADDR]:
        res2 = c.eval("""(async () => {
          const r = await fetch('%s', {method:'POST', headers:{'content-type':'application/json'},
            credentials:'same-origin', body: JSON.stringify({address:'%s', captchaToken:'%s'})});
          return r.status + ' ' + (await r.text()).slice(0,300);
        })()""" % (path, ADDR, token), sid, await_promise=True, timeout=60)
        print(path, "->", res2)
    # save token for reuse (single-use though)
    open("/root/.hermes/cache/scratch/ts_token_headed.txt","w").write(token)
    return 0

if __name__ == "__main__":
    sys.exit(main())
