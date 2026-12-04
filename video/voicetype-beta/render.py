"""Reproducible 1080p motion design. Native Simulator captures, explicit illustrated scene."""
from pathlib import Path
from functools import lru_cache
import json, math, subprocess, sys
from PIL import Image, ImageDraw, ImageFont, ImageFilter
import numpy as np
P=Path(__file__).resolve().parent; A=P/'assets'; O=P/'renders'
W,H=1080,1920; FPS=30
BLACK=(19,21,25); INK=(24,27,31); GOLD=(255,199,74); WHITE=(247,247,243); GRAY=(161,168,176); LIGHT=(239,240,235)
CN='/System/Library/Fonts/Hiragino Sans GB.ttc'
EN='/System/Library/Fonts/Avenir Next.ttc'
@lru_cache(None)
def font(size,bold=True): return ImageFont.truetype(CN,size,index=2 if bold else 0)
@lru_cache(None)
def latin(size):return ImageFont.truetype(EN,size,index=1)
def ease(x): x=max(0,min(1,x));return 1-(1-x)**3
def smooth(x):x=max(0,min(1,x));return x*x*(3-2*x)
def mix(a,b,t):return tuple(round(v+(w-v)*t) for v,w in zip(a,b))
def txt(im,s,x,y,size=60,color=WHITE,bold=True,anchor=None):
 ImageDraw.Draw(im).text((int(x),int(y)),s,font=font(size,bold),fill=color,anchor=anchor,stroke_width=0)
def line(im,s,x,y,size=60,color=WHITE,start=0,t=1):
 p=ease((t-start)/.55)
 if p<=0:return
 layer=Image.new('RGBA',(W,H));txt(layer,s,x,y+44*(1-p),size,color)
 if p<1:layer.putalpha(layer.getchannel('A').point(lambda a:int(a*p)))
 im.paste(layer,(0,0),layer)
def rr(im,box,r,fill,outline=None,width=1):ImageDraw.Draw(im).rounded_rectangle(tuple(int(v) for v in box),r,fill,outline,width)
def capsule(im,s,x,y,w,color=GOLD,ink=INK,size=30):
 rr(im,(x,y,x+w,y+64),32,color);txt(im,s,x+w/2,y+31,size,ink,anchor='mm')
def wave(im,t,x,y,w,h,color=GOLD,n=31):
 d=ImageDraw.Draw(im)
 for i in range(n):
  a=.17+.83*abs(math.sin(i*.64+t*4.1)*math.cos(i*.13-t*1.65))
  bh=10+h*a;px=x+i*w/(n-1)
  d.rounded_rectangle((int(px-5),int(y-bh/2),int(px+5),int(y+bh/2)),5,fill=color)
@lru_cache(None)
def bg(light=False):
 yy,xx=np.mgrid[0:H,0:W];g=np.exp(-((xx-850)**2/(700**2)+(yy-600)**2/(1000**2)))
 base=np.array(LIGHT if light else BLACK,dtype=float)
 arr=base[None,None,:]+g[:,:,None]*np.array([8,7,1] if light else [13,12,5])[None,None,:]
 return Image.fromarray(np.uint8(np.clip(arr,0,255)),'RGB')
def header(im,light=False):
 c=INK if light else WHITE;d=ImageDraw.Draw(im)
 for i,h in enumerate([16,30,45,24]):rr(im,(94+i*12,117-h/2,99+i*12,117+h/2),2,c)
 rr(im,(150,90,155,144),2,GOLD if not light else (216,155,24))
 txt(im,'VoiceType',175,90,38,c)
 txt(im,'iPhone 语音键盘',94,164,25,GRAY if not light else (106,109,111),False)
@lru_cache(None)
def picture(name,w):
 a=Image.open(A/name).convert('RGB');return a.resize((w,round(a.height*w/a.width)),Image.Resampling.LANCZOS)
def phone(im,name,x,y,w,opacity=1):
 a=picture(name,w);h=a.height;rr(im,(x-14,y-14,x+w+14,y+h+14),66,(60,62,65))
 mask=Image.new('L',a.size,0);ImageDraw.Draw(mask).rounded_rectangle((0,0,w,h),52,fill=255)
 im.paste(a,(int(x),int(y)),mask)
 return h

def scene(k,t,duration,version='general'):
 light=k in ['benefit','vocabulary'];im=bg(light).copy();header(im,light)
 c=INK if light else WHITE;d=ImageDraw.Draw(im)
 if k=='hook':
  txt(im,'长消息，',92,298,112)
  txt(im,'懒得打？',92,435,128,GOLD)
  # Deliberately stylized message illustration, not a fabricated product capture.
  y=718+30*(1-ease(t/.65));rr(im,(92,y,900,y+288),40,(36,39,44),outline=(62,65,70),width=2)
  txt(im,'正在输入…',134,y+38,28,GRAY,False)
  full='明天下午三点，和 Alex 确认\n下周的项目安排，再把会议\n纪要发给大家……'
  shown=full[:max(0,int((t-.4)*16))]
  txt(im,shown,134,y+100,37,WHITE,False)
  line(im,'又不想让对方',92,1100,55,start=1.6,t=t)
  line(im,'听 60 秒语音。',92,1178,65,start=1.85,t=t)
  rr(im,(92,1334,900,1478),40,GOLD)
  wave(im,t,145,1406,540,58,INK)
  txt(im,'60″',803,1408,56,INK,anchor='mm')
  txt(im,'场景示意',94,1580,23,GRAY,False)
 elif k=='benefit':
  line(im,'你说话。',92,290,114,c,t=t)
  line(im,'对方收文字。',92,440,105,(180,119,8),start=.14,t=t)
  rr(im,(92,700,900,888),38,INK)
  wave(im,t,153,794,687,77,GOLD)
  # Audio-to-text visual translation; no elapsed-speed claim.
  a=ease((t-.65)/.8);yy=995+90*(1-a)
  rr(im,(92,yy,900,yy+346),38,(255,255,255),outline=(216,218,212),width=2)
  rr(im,(128,yy+43,556,yy+103),14,(255,225,155))
  txt(im,'周五下午 3 点',148,yy+44,43,INK)
  txt(im,'和 Alex 确认下周安排。',131,yy+127,43,INK)
  txt(im,'地址：创意园 2 楼。',131,yy+207,43,INK)
  line(im,'能扫读  ·  能复制  ·  方便回头找',92,1456,37,INK,start=1.8,t=t)
  txt(im,'场景示意 · 识别结果请检查后发送',94,1580,23,(111,114,114),False)
 elif k=='product':
  line(im,'开口，把话写下来。',92,274,73,t=t)
  # Slide and settle native Simulator home with readable scale.
  xx=154+80*(1-ease(t/.6));yy=500+30*math.sin(t*.45)
  phone(im,'simulator-home.png',xx,yy,540)
  capsule(im,'01',717,620,96)
  txt(im,'先启用',704,711,35);txt(im,'麦克风',704,760,35)
  capsule(im,'02',717,1010,96)
  txt(im,'回输入框',704,1100,34);txt(im,'开始说',704,1150,34)
  txt(im,'Simulator 界面 · 需按引导设置键盘',94,1760,24,GRAY,False)
 elif k=='vocabulary':
  line(im,'常说的专有名词，',92,272, 70,c,t=t)
  line(im,'自己加入词库。',92,366,84,(180,119,8),start=.1,t=t)
  # Real native UI, cropped in the edit for a readable vocabulary close-up.
  shot=Image.open(A/'simulator-dictation.png').convert('RGB')
  # Source rectangle includes the personal-vocabulary section and genuine helper text.
  crop=shot.crop((45,1370,1245,2425));crop=crop.resize((808,741),Image.Resampling.LANCZOS)
  y=659+40*(1-ease(t/.6));rr(im,(80,y-12,912,y+753),38,(214,216,210))
  mask=Image.new('L',crop.size);ImageDraw.Draw(mask).rounded_rectangle((0,0,808,741),28,fill=255)
  im.paste(crop,(92,int(y)),mask)
  capsule(im,'人名',92,1460,205,INK,WHITE,34)
  capsule(im,'客户名',326,1460,239,INK,WHITE,34)
  capsule(im,'行业术语',594,1460,306,INK,WHITE,34)
  txt(im,'Simulator 界面 · 演示词汇',94,1662,24,(103,109,110),False)
  txt(im,'词汇作为识别提示，结果请核对',94,1705,24,(103,109,110),False)
 elif k=='pricing':
  line(im,'不想再多一份月费？',92,293, 68,t=t)
  # Giant clear purchase-model promise, without implying free or superiority.
  line(im,'无订阅',88,490,168,GOLD,start=.18,t=t)
  line(im,'按用量付费',92,740,104,start=.45,t=t)
  d=ImageDraw.Draw(im)
  for i in range(3):
   y=1016+i*170;p=ease((t-.65-i*.17)/.55)
   rr(im,(92+100*(1-p),y,900+100*(1-p),y+126),28,(37,40,44))
   txt(im,['偶尔回长消息','写邮件草稿','记突然冒出的灵感'][i],139+100*(1-p),y+34,44,WHITE)
  txt(im,'适合需要时才用的人',94,1580,40,GRAY,False)
 elif k=='cta':
  line(im,'带一段你',92,292,100,t=t)
  line(im,'最懒得打的话，',92,422,96,GOLD,start=.1,t=t)
  line(im,'来试试。',92,548,108,start=.23,t=t)
  capsule(im,'TestFlight 公测招募',92,739,628,GOLD,INK,38)
  # Stable QR held for the whole final scene, large enough after recompression.
  qr=picture('testflight-qr.png',384)
  im.paste(qr,(94,887))
  txt(im,'iPhone',526,917,49)
  txt(im,'iOS 17+',526,990,35,GRAY)
  txt(im,'先安装 TestFlight',526,1095,30)
  txt(im,'再扫码加入',526,1150,36,GOLD)
  txt(im,'VoiceType Keyboard',94,1340,46)
  txt(im,'testflight.apple.com/join/RrfrXxvD',94,1430, 32,GRAY,False)
  txt(im,'无订阅 · 按量付费 · 需联网转写',94,1540,30,GRAY,False)
  txt(im,'测试额度以 App 内显示为准',94,1600,26,GRAY,False)
 # Discreet moving editorial progress bar inside vertical safe zone.
 p=min(1,t/max(.1,duration));rr(im,(94,1818,902,1822),2,(195,197,191) if light else (63,65,65));rr(im,(94,1818,94+808*p,1822),2,(170,117,18) if light else GOLD)
 return im

def frame(plan,t,version='general'):
 for i,s in enumerate(plan['scenes']):
  if t<s['start']+s['duration'] or i==len(plan['scenes'])-1:break
 u=t-s['start'];im=scene(s['key'],u,s['duration'],version)
 # Short directional gold wipe between chapters, no long blank fades.
 if i>0 and u<.22:
  p=smooth(u/.22);x=int(-W+2*W*p)
  ImageDraw.Draw(im).polygon([(x-120,0),(x+W,0),(x+W-120,H),(x-240,H)],fill=GOLD)
 return im

def main():
 plan=json.loads((P/'plan.json').read_text());O.mkdir(exist_ok=True)
 if '--stills' in sys.argv:
  frames=[]
  for i,s in enumerate(plan['scenes']):
   im=frame(plan,s['start']+min(2.9,s['duration']-.4));im.save(O/f'scene-{i+1}.jpg',quality=93)
   frames.append(im.resize((270,480)))
  sheet=Image.new('RGB',(270*3,480*2));
  for i,f in enumerate(frames):sheet.paste(f,(i%3*270,i//3*480))
  sheet.save(O/'contact-sheet.jpg',quality=94)
  cover=scene('hook',3,5);cover.save(O/'VoiceType-cover.png')
  return
 dest=O/'VoiceType-beta-vertical.mp4'
 cmd=['ffmpeg','-v','error','-y','-f','rawvideo','-pix_fmt','rgb24','-s',f'{W}x{H}','-r',str(FPS),'-i','-','-i',str(A/'master.wav'),'-c:v','libx264','-preset','fast','-crf','18','-profile:v','high','-level:v','4.1','-pix_fmt','yuv420p','-c:a','aac','-b:a','192k','-ar','48000','-movflags','+faststart','-t',str(plan['duration']),str(dest)]
 proc=subprocess.Popen(cmd,stdin=subprocess.PIPE)
 n=round(plan['duration']*FPS)
 for f in range(n):
  proc.stdin.write(frame(plan,f/FPS).tobytes())
  if f%150==0:print(f'{f}/{n} frames',flush=True)
 proc.stdin.close();assert proc.wait()==0
 print(dest,flush=True)
if __name__=='__main__':main()
