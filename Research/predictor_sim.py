"""Simulates head bounce on a treadmill seen by a slow, delayed camera, and measures how well the
oscillator-model filter in Readmill.swiftpm/Motion/HeadMotionModel.swift predicts the head position
at display time. Keep it in step with any change to that filter.
Run: python3 predictor_sim.py   (RMS error in mm; 21.2 = no compensation at all)"""
import math, random

class Rhythm:  # mirrors RhythmEstimator
    TOL=0.2; LOCK=2; CAP=6           # periodTolerance, stepsToLock, maxConsistentSteps
    GATE=(0.008,0.015)               # gateStart, gateFull: peak-to-peak bounce, metres
    def __init__(s): s.per=None; s.lc=None; s.pt=None; s.pv=0; s.armed=False; s.n=0; s.p2p=0; s.hi=0; s.lo=0
    def up(s,y,t):
        s.hi=max(s.hi,y); s.lo=min(s.lo,y)
        if y<-0.004: s.armed=True
        if s.pt is not None and s.armed and s.pv<0 and y>=0:
            c=s.pt+(t-s.pt)*(-s.pv/(y-s.pv))
            if s.lc is not None:
                p=c-s.lc
                if 0.25<=p<=0.9:
                    if s.per is not None and abs(p-s.per)<=s.TOL*s.per:
                        s.per=.7*s.per+.3*p; s.n=min(s.n+1,s.CAP)
                    else:
                        s.n=max(s.n-1,0)
                        if s.n==0: s.per=p
                else: s.n=max(s.n-1,0)
            s.lc=c; s.armed=False
            sw=s.hi-s.lo; s.p2p=sw if s.p2p==0 else .7*s.p2p+.3*sw; s.hi=0; s.lo=0
        s.pt=t; s.pv=y
    def w(s,t):
        if s.per and s.n>=s.LOCK and s.lc is not None and t-s.lc<2: return 2*math.pi/s.per
    def gate(s):  # 0..1: how much of the predicted bounce to apply
        a,b=s.GATE; return min(max((s.p2p-a)/(b-a),0),1)
class OscAxis:
    def __init__(s): s.b=None; s.p=0; s.v=0
    def up(s,z,dt,a,w,tau=1.5):
        pb=z if s.b is None else s.b; s.b=pb+(z-pb)*(1-math.exp(-dt/tau))
        m=z-s.b; be=a*a/(2-a)
        if w:
            c,sn=math.cos(w*dt),math.sin(w*dt)
            pr=s.p*c+s.v/w*sn; vr=-s.p*w*sn+s.v*c
        else: pr=s.p+s.v*dt; vr=s.v
        r=m-pr; s.p=pr+a*r; s.v=vr+be*r/dt
def run(f=2.8,A=0.03,fps=20,lat=0.07,smooth=0.4,noise=0.0015,lead=0.0,T=30,seed=1,fdrift=0.0,gain=1.0):
    random.seed(seed)
    ph=lambda t: 2*math.pi*(f*t+0.5*fdrift*t*t)  # cadence slowly changing
    bounce=lambda t: A*math.sin(ph(t))
    true=lambda t: bounce(t)+0.01*math.sin(2*math.pi*0.05*t)
    ax=OscAxis(); rh=Rhythm(); a=1-0.8*smooth
    caps=[i/fps+random.uniform(-0.003,0.003) for i in range(int(T*fps))]
    ci=0; last=None; err=[]
    for k in range(int(T*60)):
        td=k/60
        while ci<len(caps) and caps[ci]+lat<=td:
            tc=caps[ci]; z=true(tc)+random.gauss(0,noise)
            dt=1/30 if last is None else tc-last
            ax.up(z,dt,a,rh.w(tc)); rh.up(ax.p,tc); last=tc; ci+=1
        if last is None or td<5: continue
        h=td+lead-last; w=rh.w(last)
        pred=rh.gate()*(ax.p*math.cos(w*h)+ax.v/w*math.sin(w*h)) if w else 0
        err.append(gain*pred-bounce(td))
    return round(1000*math.sqrt(sum(e*e for e in err)/len(err)),1)
print("baseline no comp: 21.2")
for fps in [30,20,15]:
    print(f"run 168spm {fps}fps smoothing sweep:",{s:run(fps=fps,smooth=s) for s in [0,0.2,0.4,0.6]})
print("walk 108spm 20fps:",{s:run(f=1.8,fps=20,smooth=s) for s in [0,0.2,0.4]})
print("cadence drifting 20fps s=0.2:",run(fps=20,smooth=0.2,fdrift=0.02))
print("noise 3mm 20fps:",{s:run(fps=20,smooth=s,noise=0.003) for s in [0,0.2,0.4,0.6]})
print("lead sweep s=0.2:",{l:run(fps=20,smooth=0.2,lead=l/1000) for l in [0,10,20]})
print("gain sweep s=0.2:",{g:run(fps=20,smooth=0.2,gain=g) for g in [0.6,0.8,1.0]})
