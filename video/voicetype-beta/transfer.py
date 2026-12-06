from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from pathlib import Path
import secrets,json
P=Path(__file__).resolve().parent
TOKEN=json.loads((P/'evidence/transfer.json').read_text())['url'].split('/')[-2]
base=f'/{TOKEN}'
class Handler(BaseHTTPRequestHandler):
 def do_GET(self):
  if self.path==base or self.path==base+'/':
   data=f'''<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1"><title>VoiceType 成片</title><body style="font:20px system-ui;background:#17191d;color:white;padding:24px"><h2>VoiceType 公测招募视频</h2><p>1080p · 33 秒</p><video controls playsinline style="width:100%;max-height:60vh" src="{base}/VoiceType.mp4"></video><p><a style="color:#ffc74a" href="{base}/VoiceType.mp4" download>下载视频</a></p><p><a style="color:#ffc74a" href="{base}/cover.png" download>下载封面</a></p></body>'''.encode()
   caption=(P/'publish-caption.txt').read_text()
   extra='<h3>发布文案</h3><textarea id="cap" readonly style="width:100%;height:250px;font-size:18px">'+caption+'</textarea><p><button style="padding:20px;font-size:22px" onclick="let t=document.getElementById(\'cap\');t.focus();t.select();t.setSelectionRange(0,t.value.length);document.execCommand(\'copy\');this.textContent=\'已复制文案\'">复制发布文案</button></p>'
   data=data.replace(b'</body>',extra.encode()+b'</body>')
   self.send_response(200);self.send_header('Content-Type','text/html;charset=utf-8');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data);return
  mapping={base+'/VoiceType.mp4':('renders/VoiceType-beta-vertical.mp4','video/mp4'),base+'/cover.png':('renders/VoiceType-cover.png','image/png')}
  if self.path not in mapping:self.send_error(404);return
  file,mime=mapping[self.path];data=(P/file).read_bytes();start=0;end=len(data)-1;partial=False
  r=self.headers.get('Range')
  if r and r.startswith('bytes='):
   vals=r[6:].split('-');start=int(vals[0] or 0);end=min(end,int(vals[1]) if vals[1] else end);partial=True
  self.send_response(206 if partial else 200);self.send_header('Content-Type',mime);self.send_header('Accept-Ranges','bytes');self.send_header('Content-Length',str(end-start+1))
  if partial:self.send_header('Content-Range',f'bytes {start}-{end}/{len(data)}')
  self.end_headers()
  try:self.wfile.write(data[start:end+1])
  except BrokenPipeError:pass
 def log_message(self,*args):pass
url=f'http://192.168.2.48:8767{base}/'
(P/'evidence/transfer.json').write_text(json.dumps({'url':url}))
print(url,flush=True)
ThreadingHTTPServer(('192.168.2.48',8767),Handler).serve_forever()
