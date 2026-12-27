"""Mock-based Lua 5.1 regression check for the Loot Bay map client.
No MTA, client/server connection, rendering, or game CPU/GPU estimate.
Python 3.12, lupa.lua51 and numpy. Run python tools/test_streaming.py . --cold
"""
from pathlib import Path
from functools import lru_cache
import argparse
import json
import struct
import xml.etree.ElementTree as ET
import numpy as np
from lupa.lua51 import LuaRuntime

MOCK=r"""
root,resourceRoot,localPlayer = {},{},{x=25,y=-110,z=1104.65,dim=7300}
local elements, timers, events, commands, pending, known = {[root]=true,[resourceRoot]=true,[localPlayer]=true}, {},{},{},{},{}
local clock, frame, allocated, dffs, nextID, dir, speed = 0, 0, {}, {}, 21000, 0, 0
local liveTXD, peakTXD, requested, peakReq, groundms, groundFiles, groundBytes = 0,0,0,0,nil,nil,nil
local stats, issues, reqCount, reqBytes, totalRead = {}, {}, 0,0,0
local function inc(k) stats[k]=(stats[k] or 0)+1 end
local bindings, cols, handles={},{},0
local recycled, failedDownload, failedImport = {}, false, false
local origSort=table.sort
function table.sort(t,cmp) inc('sorts') return origSort(t,cmp) end
function guiGetScreenSize() return 1920,1080 end
function getFPSLimit() return 60 end
function getTickCount() return clock end
function getCameraMatrix() return localPlayer.x,localPlayer.y,localPlayer.z+2,localPlayer.x+dir,localPlayer.y+(dir==0 and 1 or 0),localPlayer.z+2,0,70 end
function getElementPosition(e) return e.x,e.y,e.z end
function getPedOccupiedVehicle() return false end
function getElementVelocity() return dir*speed/50,0,0 end
function getElementDimension(e) return e.dim end
function getElementInterior() return 0 end
function getElementModel(e) return e.id end
function getOcclusionsEnabled() return true end
function setOcclusionsEnabled() return true end
function setElementDimension(e,d) e.dim=d return true end
function setElementPosition(e,x,y,z) e.x,e.y,e.z=x,y,z return true end
function setElementRotation() return true end
function setElementFrozen() return true end
function setObjectBreakable() return true end
function setElementDoubleSided() return true end
function setElementStreamable() return true end
function setElementCollisionsEnabled(e,v) e.solid=v return true end
function isElementStreamedIn(e) return e.dim==7300 end
function isElement(e) return elements[e]==true end
function addCommandHandler(k,f) commands[k]=f end
function addEvent() end
function addEventHandler(k,e,f) events[k]=events[k] or {}; events[k][f]=true; return true end
function removeEventHandler(k,e,f) events[k][f]=nil return true end
function emit(k,...) for f in pairs(events[k] or {}) do f(...) end end
function cmd(k,v) commands[k](k,v) end
function outputDebugString(s) issues[#issues+1]=s end
function outputChatBox(s) end
function triggerServerEvent(k)
    if k=='customMap:groundReady' then
        groundms,groundFiles,groundBytes=clock,reqCount,reqBytes
    end
    return true
end
function setTimer(f,ms,n,...)
    local t={f=f,due=clock+ms,interval=ms,reps=n,args={...}}
    timers[t]=true
    return t
end
function isTimer(t) return timers[t]==true end
function killTimer(t) timers[t]=nil end
function fileExists(p) inc('exists') return (warm or known[p] or false) and sizes[p]~=nil end
function downloadFile(p)
    assert(sizes[p],p)
    inc('download')
    reqCount,reqBytes=reqCount+1,reqBytes+sizes[p]
    requested=requested+1
    peakReq=math.max(peakReq,requested)
    pending[#pending+1]={due=frame+((warm or known[p]) and 1 or latency),path=p}
    return true
end
function fileOpen(p)
    inc('open')
    assert(known[p] or warm,'not ready '..p)
    handles=handles+1
    return {path=p,pos=0,size=assert(sizes[p])}
end
function fileClose(f) assert(not f.closed); f.closed=true; handles=handles-1; return true end
function fileGetSize(f) return f.size end
function fileGetPos(f) return f.pos end
function fileSetPos(f,p) f.pos=math.min(p,f.size); return f.pos end
function fileRead(f,n)
    inc('read')
    local p=f.pos
    f.pos=p+n
    totalRead=totalRead+n
    return readBytes(f.path,p,n)
end
local function new(kind,t) t.kind=kind; elements[t]=true; return t end
function destroyElement(e)
    assert(elements[e])
    elements[e]=nil
    if e.kind=='txd' then liveTXD=liveTXD-e.bytes end
    inc('destroy')
    return true
end
function engineRequestModel()
    inc('alloc')
    if reuseIDs and #recycled>0 then
        local id=table.remove(recycled)
        allocated[id]=true
        return id
    end
    nextID=nextID+1
    allocated[nextID]=true
    return nextID
end
function engineFreeModel(id)
    assert(allocated[id])
    for obj in pairs(elements) do
        if obj.kind=='object' and obj.id==id then
            obj.id=1337
            inc('objectIdReset')
        end
    end
    bindings[id], cols[id]=nil,nil
    allocated[id]=nil
    if reuseIDs then recycled[#recycled+1]=id end
    dffs[id]=nil
    inc('free')
    return true
end
function engineSetModelLODDistance(id,d) assert(allocated[id]); inc('lod'); return true end
function engineLoadCOL(p)
    assert(warm or known[p],p)
    inc('col')
    return new('col',{path=p})
end
function engineRestoreCOL() return true end
function engineRestoreModel() return true end
function engineReplaceCOL(e,id) assert(elements[e] and allocated[id]); cols[id]=e; return true end
function engineLoadDFF(p)
    assert(warm or known[p],p)
    inc('dff')
    return new('dff',{name=assert(p:match('([^/]+)%.dff$'))})
end
function engineReplaceModel(e,id)
    assert(elements[e] and allocated[id])
    if solids[e.name] then assert(cols[id] and elements[cols[id]],e.name..' has no COL') end
    for _,tid in ipairs(required[e.name] or {}) do
        local entry=bindings[id] and bindings[id][tid]
        assert(entry and elements[entry],e.name..' missing txd '..tid)
    end
    dffs[id]=e.name
    return true
end
function engineLoadTXD(data)
    local n=sizes[data] or #data
    local tids={}
    if sizes[data] then data=readBytes(data,0,n) end
    do
        assert(data:byte(1)==22,'not a TXD')
        local a,b,c,d=data:byte(5,8)
        assert(n==12+a+256*b+65536*c+16777216*d,'bad TXD length')
        local count,pos=data:byte(25)+data:byte(26)*256,29
        for j=1,count do
            assert(data:byte(pos)==21,'incorrect texture header')
            local tid=assert(tonumber(data:sub(pos+35,pos+39)),'unknown texture name')
            assert(not tids[tid], 'duplicate texture in TXD: '..tid)
            tids[tid]=true
            a,b,c,d=data:byte(pos+4,pos+7)
            pos=pos+12+a+256*b+65536*c+16777216*d
        end
        assert(pos+11==#data and data:byte(pos)==3,'bad TXD extension')
    end
    inc('txd')
    liveTXD=liveTXD+n
    peakTXD=math.max(peakTXD,liveTXD)
    return new('txd',{bytes=n,tids=tids,seen={}})
end
function engineImportTXD(e,id)
    assert(elements[e] and allocated[id])
    inc('imports')
    if reuseIDs and e.seen[id] then inc('duplicateImport'); return false end
    if faults and not failedImport and next(e.seen) then
        inc('rejectedSharedImport')
        failedImport=true
        return false
    end
    e.seen[id]=true
    bindings[id]=bindings[id] or {}
    for tid in pairs(e.tids) do bindings[id][tid]=e end
    return true
end
function createObject(id,x,y,z,rx,ry,rz,low)
    inc('create')
    return new('object',{id=id,x=x,y=y,z=z,dim=0,low=low})
end
function setElementModel(e,id) inc('setModel'); e.id=id; return true end
function processLineOfSight()
    inc('rays')
    for e in pairs(elements) do
        if e.kind=='object' and e.solid and e.dim==7300 and floors[dffs[e.id]] then
            return true,25,-110,1103.4524,e
        end
    end
    return false
end
function begin(mode)
    cmd('lootbayperf',mode)
    source=resourceRoot
    emit('onClientResourceStart')
    emit('customMap:enter',7300,1100,25,-110,1103.45)
end
function finish()
    source=resourceRoot
    emit('customMap:leave')
end
function step(x,y,d,s)
    localPlayer.x,localPlayer.y,dir,speed=x,y,d,s
    frame=frame+1
    clock=math.floor(frame*1000/60+0.5)
    local prev=pending
    pending={}
    source=resourceRoot
    for _,req in ipairs(prev) do
        if req.due<=frame then
            requested=requested-1
            if faults and not failedDownload and req.path=='models/obj_0083.col' then
                failedDownload=true
                inc('failedDownload')
                emit('onClientFileDownloadComplete',req.path,false)
            else
                known[req.path]=true
                emit('onClientFileDownloadComplete',req.path,true)
            end
        else pending[#pending+1]=req end
    end
    source=root
    emit('onClientPreRender',1000/60)
    for t in pairs(timers) do
        if t.due<=clock then
            t.due=t.due+t.interval
            if t.reps>0 then t.reps=t.reps-1; if t.reps==0 then timers[t]=nil end end
            t.f(unpack(t.args))
        end
    end
    emit('onClientRender')
end
function snapshot()
    local active, tris, lo, hi, elem, ids = {},0,0,0,0,0
    for e in pairs(elements) do
        if e.kind then elem=elem+1 end
        if e.kind=='object' and e.dim==7300 then
            local name=assert(dffs[e.id], 'object without model')
            tris=tris+assert(tricounts[name],name)
            if e.low then lo=lo+1 else hi=hi+1 end
            if e.solid then active[name]=true end
        end
    end
    for _ in pairs(allocated) do ids=ids+1 end
    return {handles=handles,active=active,tris=tris,hi=hi,lo=lo,txd=liveTXD,peak=peakTXD,ids=ids,elems=elem,ops=stats,issues=issues,reqs=reqCount,bytes=reqBytes,peakReq=peakReq,read=totalRead,groundms=groundms,groundFiles=groundFiles,groundBytes=groundBytes}
end
"""

def distsq(p,a,b):
    ab=b-a
    u=((p-a)*ab).sum(axis=1)/np.maximum((ab*ab).sum(axis=1),1e-20)
    offset=a+np.clip(u,0,1)[:,None]*ab-p
    return (offset*offset).sum(axis=1)

def near_tri(tris,point,r):
    a,b,c=tris.transpose(1,0,2)
    if any(np.any(distsq(point,v,w)<=r*r) for v,w in ((a,b),(b,c),(c,a))):
        return True
    ab,ac,ap=b-a,c-a,point-a
    n=np.cross(ab,ac)
    n2=(n*n).sum(axis=1)
    u=np.sum(np.cross(ap,ac)*n,axis=1)
    v=np.sum(np.cross(ab,ap)*n,axis=1)
    return bool(np.any((n2>0)&(u>=0)&(v>=0)&(u+v<=n2)&(np.sum(n*ap,axis=1)**2<=r*r*n2)))

def floor_hit(tris,point):
    a,b,c=tris.transpose(1,2,0)
    x,y=point[:2]
    den=(b[1]-c[1])*(a[0]-c[0])+(c[0]-b[0])*(a[1]-c[1])
    with np.errstate(divide='ignore',invalid='ignore'):
        w=((b[1]-c[1])*(x-c[0])+(c[0]-b[0])*(y-c[1]))/den
        v=((c[1]-a[1])*(x-c[0])+(a[0]-c[0])*(y-c[1]))/den
        h=w*a[2]+v*b[2]+(1-w-v)*c[2]
        return bool(np.any((w>=0)&(v>=0)&(w+v<=1)&(np.abs(h-3.45)<0.5)))

class Coverage:
    def __init__(self,path,data,models):
        self.blocks=[]
        self.vertices={}
        for i in range(1,len(data)+1):
            row=data[i]
            name=row[1]
            if not models[name][2]:
                continue
            assert not row[5], 'This check assumes zero Z rotation'
            origin=np.array([row[j] for j in range(2,5)])
            file=path/'models'/(name+'.col')
            with file.open('rb') as f:
                header=f.read(120)
            assert header[:4]==b'COL3'
            low,high=np.array(struct.unpack_from('<6f',header,32)).reshape(2,3)+origin
            if high[1]<-122 or low[1]>-98: continue
            self.blocks.append((name,origin,file,low,high))
        self.mins=np.array([row[3] for row in self.blocks])
        self.maxs=np.array([row[4] for row in self.blocks])

    @lru_cache(None)
    def probe(self,x):
        point=np.array([x,-110.,4.65])
        radius=12.0
        near=set()
        floor=set()
        possible=np.all((self.mins<=point+radius)&(self.maxs>=point-radius),axis=1)
        for i in np.flatnonzero(possible):
            name,origin,file,_,_=self.blocks[i]
            if i not in self.vertices:
                data=file.read_bytes()
                n=struct.unpack_from('<H',data,76)[0]
                vo,fo=struct.unpack_from('<2I',data,96)
                if not n: continue
                idx=np.frombuffer(data,dtype='<u2',count=4*n,offset=fo+4).reshape(-1,4)[:,:3]
                verts=np.frombuffer(data,dtype='<i2',count=(int(idx.max())+1)*3,offset=vo+4).reshape(-1,3)/128+origin
                mesh=verts[idx]
                self.vertices[i]=(mesh,mesh.min(axis=1),mesh.max(axis=1))
            mesh,lo,hi=self.vertices[i]
            good=np.all((lo<=point+radius)&(hi>=point-radius),axis=1)
            if not good.any():continue
            tris=mesh[good]
            if near_tri(tris,point,radius): near.add(name)
            if floor_hit(tris,point): floor.add(name)
        return near,floor

def run(resource,args):
    meta=ET.parse(resource/'meta.xml')
    def make_lua():
        return LuaRuntime(encoding='latin-1',unpack_returned_tuples=True)
    lua=make_lua()
    G=lua.globals()
    files={el.get('src'):(resource/el.get('src')).stat().st_size for el in meta.findall('file')}
    G.sizes=lua.table_from(files)
    G.warm=not args.cold
    G.latency=args.latency
    G.reuseIDs=args.recycle_ids
    G.faults=args.faults
    @lru_cache(maxsize=256)
    def cached(path):return (resource/path).read_bytes()
    G.readBytes=lambda path,pos,n:cached(path)[pos:pos+n]
    lua.execute(MOCK)
    reference=make_lua()
    reference.execute((resource/'map_data.lua').read_bytes())
    ref=reference.globals()
    count={k:v[5] for k,v in ref.customMapModels.items()}
    count.update({v[1]:v[6] for v in ref.customMapHLODs.values()})
    G.tricounts=lua.table_from(count)
    G.solids=lua.table_from({k:v[2] for k,v in ref.customMapModels.items()})
    G.required=lua.table_from({k:lua.table_from(list(v[3].values())) for k,v in ref.customMapModels.items()})
    cov=Coverage(resource,ref.customMapData,ref.customMapModels)
    near,floors=cov.probe(25)
    G.floors=lua.table_from({k:True for k in floors})
    for node in meta.findall('script'):
        if node.get('type') in ('client','shared'):
            path=resource/node.get('src')
            lua.execute(path.read_bytes(),name=str(path))
    G.begin(args.mode)
    samples=[]
    checks=[]
    def sample(st):
        samples.append((st.tris,st.hi,st.lo,st.txd))
    def check(st,x):
        prox,floor=cov.probe(x)
        loaded=set(st.active.keys())
        checks.append((len(prox),len(prox&loaded),bool(floor),bool(floor&loaded)))
    for i in range(60*args.settle):
        G.step(25,-110,0,0)
        if i%3==2:sample(G.snapshot())
    spawn=G.snapshot()
    spawn_ops=dict(spawn.ops)
    check(spawn,25)
    samples_at_spawn=len(samples)
    # Horizontal stress test at fixed height. This is not a driveable path guarantee.
    for xa,xb in [(25,-435),(-435,435),(435,25)]:
        steps=round(abs(xb-xa)*60/args.speed)
        d=1 if xb>xa else -1
        prev=0
        for i in range(1,steps+1):
            x=xa+(xb-xa)*i/steps
            G.step(x,-110,d,args.speed)
            if i%3==0:sample(G.snapshot())
            if abs(x-xa)>=prev+5-1e-8:
                prev+=5
                check(G.snapshot(),xa+d*prev)
    end=G.snapshot()
    ops={k:v-spawn_ops.get(k,0) for k,v in end.ops.items()}
    G.finish()
    released=G.snapshot()
    assert not any((released.handles,released.elems,released.ids,released.txd)), "Resource leak"
    assert spawn.groundms is not None, "Spawn not confirmed"
    if args.faults:
        assert end.ops.failedDownload and end.ops.rejectedSharedImport and spawn.groundms >= 5000
        assert len(end.issues)==1 and 'obj_0083.col' in end.issues[1], list(end.issues.values())
    elif not args.recycle_ids:
        assert len(end.issues)==0, list(end.issues.values())
    route=np.array(samples[samples_at_spawn:])
    immediate,hits,totalfloors,hitfloors=map(int,np.sum(checks,axis=0))
    mb=lambda n: round(n/1024**2,2) if n is not None else None
    report=dict(resource=str(resource),mode=args.mode,cache='cold' if args.cold else 'warm',
        spawn=dict(wait_ms=spawn.groundms,requests_by_confirmation=spawn.groundFiles,
            request_MiB_by_confirmation=mb(spawn.groundBytes),tris=spawn.tris,
            hi=spawn.hi,lo=spawn.lo,txd_MiB=mb(spawn.txd),txd_peak_MiB=mb(spawn.peak),
            requests=spawn.reqs,requested_MiB=mb(spawn.bytes),reads_MiB=mb(spawn.read),
            radius12m=len(near),loaded_near=len(near&set(spawn.active.keys())),floor=sorted(floors),ops=spawn_ops),
        traverse=dict(distance_m=1740,speed_mps=args.speed,mean_tris=round(route[:,0].mean()),
            peak_tris=int(route[:,0].max()),hi_mean=round(route[:,1].mean(),1),lo_mean=round(route[:,2].mean(),1),
            txd_mean_MiB=mb(route[:,3].mean()),txd_peak_sample_MiB=mb(route[:,3].max()),txd_peak_overall_MiB=mb(end.peak),
            reads_MiB=mb(end.read-spawn.read),requests=end.reqs-spawn.reqs,requested_MiB=mb(end.bytes-spawn.bytes),
            samples=len(checks),collision_expected=immediate,collision_loaded=hits,collision_pct=round(100*hits/immediate,2),
            floor_expected=totalfloors,floor_loaded=hitfloors,ops=ops),
        released=dict(handles=released.handles,elements=released.elems,ids=released.ids,txd_bytes=released.txd),
        errors=list(end.issues.values())[:10])
    cov.probe.cache_clear()
    return report

if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('resource',type=Path,nargs='+')
    p.add_argument('--cold',action='store_true',help='Missing files resolve after a fixed latency')
    p.add_argument('--recycle-ids',action='store_true',help='Recycle model IDs and reject repeat TXD imports')
    p.add_argument('--faults',action='store_true',help='Fail one spawn download and one shared TXD import')
    p.add_argument('--latency',type=int,default=3,help='Cold fetch callback delay in 1/60 s frames')
    p.add_argument('--mode',choices=['auto','baixo','medio','alto'],default='auto')
    p.add_argument('--speed',type=float,default=25.)
    p.add_argument('--settle',type=int,default=10,help='Seconds at spawn')
    args=p.parse_args()
    for resource in args.resource:
        print(json.dumps(run(resource.resolve(),args),indent=2,sort_keys=True))

