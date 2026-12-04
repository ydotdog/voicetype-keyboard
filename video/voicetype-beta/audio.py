from pathlib import Path
import json, wave, subprocess
import numpy as np
P=Path(__file__).resolve().parent;A=P/'assets';plan=json.loads((P/'plan.json').read_text());SR=48000;N=round(plan['duration']*SR);rng=np.random.default_rng(20261002)
music=np.zeros((N,2));fx=np.zeros((N,2));voice=np.zeros((N,2));duck=np.ones(N)
def stereo(x,pan=0):return np.column_stack((x*np.sqrt((1-pan)/2),x*np.sqrt((1+pan)/2)))
def put(bus,x,at,gain=1,pan=0):
 if x.ndim==1:x=stereo(x,pan)
 start=round(at*SR);end=min(N,start+len(x))
 if end>start:bus[start:end]+=x[:end-start]*gain

def pluck(m,d=.9):
 f=440*2**((m-69)/12);t=np.arange(round(d*SR))/SR
 return (np.sin(2*np.pi*f*t)+.27*np.sin(4*np.pi*f*t)+.08*np.sin(6*np.pi*f*t))*np.exp(-t*4.5)*np.minimum(t/.007,1)
def kick():
 t=np.arange(round(.25*SR))/SR;phase=2*np.pi*np.cumsum(48+75*np.exp(-t*36))/SR
 return np.sin(phase)*np.exp(-t*16)
def hat():
 t=np.arange(round(.035*SR))/SR;n=rng.normal(0,1,len(t));return (n-np.roll(n,1))*np.exp(-t*140)
def save(name,x):
 with wave.open(str(A/name),'wb') as w:w.setnchannels(2);w.setsampwidth(2);w.setframerate(SR);w.writeframes((np.clip(x,-.99,.99)*32767).astype('<i2').tobytes())
# Sparse original 112 BPM electronic score; every sound is synthesized here.
beat=60/112
for i,t in enumerate(np.arange(0,plan['duration']-.9,beat)):
 if i%2==0:put(music,kick(),t,.10)
 if i%2==1:put(music,hat(),t,.012,.25)
 put(music,pluck([62,69,74,76,65,72,77,79][i%8]),t,.043,(-.3 if i%2 else .3))
 if i%4==0:put(music,pluck([38,41,43,45][i//8%4],2.3),t,.055)
for i,s in enumerate(plan['scenes']):
 with wave.open(str(A/f'voice-{i}.wav')) as w:x=np.frombuffer(w.readframes(w.getnframes()),dtype='<i2').astype(float)/32768
 peak=max(.01,np.max(np.abs(x)));x=x/peak*.58
 at=s['start']+.18;put(voice,np.column_stack((x,x)),at)
 st=max(0,round((at-.08)*SR));en=min(N,round((at+len(x)/SR+.1)*SR));duck[st:en]=.44
 # Precise brief transition sweep and gentle landing tone.
 t=np.arange(round(.26*SR))/SR;n=rng.normal(0,1,len(t));n=np.convolve(n,np.ones(18)/18,'same');sweep=n*np.sin(np.pi*t/.26)**2
 put(fx,sweep,s['start'],.06,-.12)
 put(fx,pluck(86,.34),s['start']+.18,.027,.18)
for at in [.4,.6,.83,1.05,1.28,1.55,1.8]:put(fx,hat(),at,.023)
# Small spatial delay on score only; narration stays centered and intelligible.
off=round(.23*SR);music[off:]+=music[:-off,::-1]*.16
fade=np.minimum(np.arange(N)/(.03*SR),1)*np.minimum((N-1-np.arange(N))/(1.3*SR),1)
music*=duck[:,None]*fade[:,None]
master=voice+music+fx;master*=min(1,.92/max(.01,np.max(np.abs(master))))
save('narration.wav',voice);save('music.wav',music);save('effects.wav',fx);save('premaster.wav',master)
subprocess.run(['ffmpeg','-v','error','-y','-i',str(A/'premaster.wav'),'-af','loudnorm=I=-16:TP=-1.5:LRA=7','-ar','48000',str(A/'master.wav')],check=True)
print('Original music, effects and Mandarin narration mixed',flush=True)
