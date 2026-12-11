#!/usr/bin/env python3
import ctypes as C
import json
cl=C.CDLL('/lib/x86_64-linux-gnu/libOpenCL.so.1')
P=C.c_void_p; U=C.c_uint; S=C.c_size_t
cl.clGetPlatformIDs.argtypes=[U,C.POINTER(P),C.POINTER(U)]
cl.clGetDeviceIDs.argtypes=[P,C.c_uint64,U,C.POINTER(P),C.POINTER(U)]
cl.clGetDeviceInfo.argtypes=[P,U,S,P,C.POINTER(S)]
def check(r):
    if r: raise RuntimeError('OpenCL error %d'%r)
def info(d,k):
    n=S(); check(cl.clGetDeviceInfo(d,k,0,None,C.byref(n)))
    b=C.create_string_buffer(n.value); check(cl.clGetDeviceInfo(d,k,n.value,b,None)); return b.raw
def number(d,k): return int.from_bytes(info(d,k),'little')
n=U(); check(cl.clGetPlatformIDs(0,None,C.byref(n)))
ps=(P*n.value)(); check(cl.clGetPlatformIDs(n,ps,None))
rows=[]
for p in ps:
    n=U(); r=cl.clGetDeviceIDs(p,4,0,None,C.byref(n))
    if r==-1: continue
    check(r); ds=(P*n.value)(); check(cl.clGetDeviceIDs(p,4,n,ds,None))
    for d in ds:
        name=info(d,0x102B).rstrip(b'\0').decode(errors='replace')
        row={'opencl_index':len(rows),'name':name}
        try:
            raw=info(d,0x410F)
            if len(raw)!=16: raise ValueError('unexpected PCI info size')
            domain,bus,dev,fn=(int.from_bytes(raw[i:i+4],'little') for i in range(0,16,4))
            row['pci_bus']=f'{domain:04x}:{bus:02x}:{dev:02x}.{fn}'
        except (RuntimeError,ValueError):
            try:
                bus=number(d,0x4008); slot=number(d,0x4009)
                row['pci_bus']=f'{bus:02x}:{slot>>3:02x}.{slot&7}'
            except RuntimeError as e: row['error']=str(e)
        rows.append(row)
print(json.dumps(rows,indent=2))
