from pathlib import Path
import asyncio, json, subprocess, shutil
import edge_tts, qrcode
P=Path(__file__).resolve().parent
A=P/'assets'; A.mkdir(exist_ok=True)
source=P.parents[1]/'build/product-restore-20261002/store-screenshots'
for short in ['home','dictation','history']:
 shutil.copy2(source/f'voicetype-store-{short}-iphone.png',A/f'simulator-{short}.png')
shutil.copy2(P.parents[1]/'VoiceType/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png',A/'icon.png')
# Exclude the abandoned device capture from all deliverables.
(A/'iphone-home.png').unlink(missing_ok=True)
scenes=[
 {'key':'hook','voice':'长消息懒得打，又不想让对方听一分钟语音？','min':4.4},
 {'key':'benefit','voice':'用说的输入，让对方收到文字。时间、地址，一眼就能找到。','min':5.3},
 {'key':'product','voice':'Voice Type，先启用麦克风，再回输入框开口说。','min':5.0},
 {'key':'vocabulary','voice':'人名、客户名、行业术语，可以加入个人词汇。','min':4.8},
 {'key':'pricing','voice':'不想再多一份月费？无订阅，按用量付费。','min':4.5},
 {'key':'cta','voice':'正在招募 iPhone 公测用户。扫码加入，拿你最常写的那段话试试。','min':7.0},
]
async def main():
 for i,s in enumerate(scenes):
  target=A/f'voice-{i}.mp3'
  if not target.exists():
   await edge_tts.Communicate(s['voice'],'zh-CN-XiaoxiaoNeural',rate='+8%').save(str(target))
  d=float(subprocess.check_output(['ffprobe','-v','error','-show_entries','format=duration','-of','csv=p=0',str(target)]))
  s['audioDuration']=d;s['duration']=round(max(s['min'],d+.6)*30)/30
  subprocess.run(['ffmpeg','-v','error','-y','-i',str(target),'-ar','48000','-ac','1',str(A/f'voice-{i}.wav')],check=True)
  print(s['key'],s['duration'],flush=True)
 t=0
 for s in scenes:s['start']=t;t+=s['duration']
 plan={'width':1080,'height':1920,'fps':30,'duration':round(t,6),'scenes':scenes,'testflight':'https://testflight.apple.com/join/RrfrXxvD','footage':'Native SwiftUI build 27 simulator screenshot harness with inert sample data; no real device imagery; illustrative messaging graphics explicitly labeled.'}
 (P/'plan.json').write_text(json.dumps(plan,ensure_ascii=False,indent=2))
 qr=qrcode.QRCode(version=None,error_correction=qrcode.constants.ERROR_CORRECT_M,box_size=12,border=4)
 qr.add_data(plan['testflight']);qr.make(fit=True);qr.make_image(fill_color='#17191D',back_color='white').save(A/'testflight-qr.png')
asyncio.run(main())
