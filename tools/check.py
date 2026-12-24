#!/usr/bin/env python3
"""check.py src out [speed] : compares brightness and coarse structure of every output frame with the source at the same time."""
import subprocess,sys,json
def fr(p):
    d=json.loads(subprocess.check_output(['ffprobe','-v','error','-select_streams','v','-show_entries','frame=pts_time','-of','json',p]))['frames']
    r=subprocess.run(['ffmpeg','-v','error','-i',p,'-fps_mode','passthrough','-vf','scale=16:16:flags=area','-f','rawvideo','-pix_fmt','gray','-'],capture_output=True).stdout
    return [(float(f['pts_time']),r[i*256:i*256+256]) for i,f in enumerate(d)]
a,b=fr(sys.argv[1]),fr(sys.argv[2]); sp=float(sys.argv[3]) if len(sys.argv)>3 else 1; bad=[];worst=0
for t,x in b:
    # in-between frames may match either neighbour
    n=sorted(a,key=lambda q:abs(q[0]-t/sp))[:3]; e=min(sum(abs(u-v) for u,v in zip(x,y))/256 for _,y in n); worst=max(worst,e)
    if e>14: bad.append(round(t,3))
print('PASS' if not bad else 'FAIL',f'{len(b)} frames, worst difference {worst:.1f}/255',bad[:8]); sys.exit(bool(bad))
