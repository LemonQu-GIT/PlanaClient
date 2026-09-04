import json, struct

data = open("scene.glb", "rb").read()
off = 12
json_data = None
while off < len(data):
    clen, ctype = struct.unpack_from("<II", data, off)
    off += 8
    chunk = data[off:off+clen]
    off += clen
    if ctype == 0x4E4F534A:
        json_data = json.loads(chunk.decode("utf-8"))

nodes = json_data.get("nodes", [])
meshes = json_data.get("meshes", [])

def mat_identity():
    return [[1,0,0,0],[0,1,0,0],[0,0,1,0],[0,0,0,1]]

def quat_to_mat(q):
    x,y,z,w = q
    return [
        [1-2*(y*y+z*z), 2*(x*y-z*w), 2*(x*z+y*w), 0],
        [2*(x*y+z*w), 1-2*(x*x+z*z), 2*(y*z-x*w), 0],
        [2*(x*z-y*w), 2*(y*z+x*w), 1-2*(x*x+y*y), 0],
        [0,0,0,1],
    ]

def mat_mul(a,b):
    r = [[0,0,0,0],[0,0,0,0],[0,0,0,0],[0,0,0,0]]
    for i in range(4):
        for j in range(4):
            r[i][j] = sum(a[i][k]*b[k][j] for k in range(4))
    return r

def node_local_matrix(n):
    m = mat_identity()
    if "matrix" in n and n["matrix"] is not None:
        mm = n["matrix"]
        m = [mm[0:4], mm[4:8], mm[8:12], mm[12:16]]
    else:
        if "rotation" in n:
            m = mat_mul(m, quat_to_mat(n["rotation"]))
        if "scale" in n:
            s = n["scale"]
            m = mat_mul(m, [[s[0],0,0,0],[0,s[1],0,0],[0,0,s[2],0],[0,0,0,1]])
        if "translation" in n:
            t = n["translation"]
            m = mat_mul(m, [[1,0,0,t[0]],[0,1,0,t[1]],[0,0,1,t[2]],[0,0,0,1]])
    return m

parent = {}
for i, n in enumerate(nodes):
    for c in n.get("children", []):
        parent[c] = i

def world_matrix(idx):
    chain = []
    cur = idx
    while True:
        chain.append(cur)
        if cur in parent:
            cur = parent[cur]
        else:
            break
    m = mat_identity()
    for ni in reversed(chain):
        m = mat_mul(m, node_local_matrix(nodes[ni]))
    return m

# find nodes whose mesh name contains eye/nose-ish keywords
for i, n in enumerate(nodes):
    midx = n.get("mesh")
    mn = ""
    if midx is not None:
        mn = meshes[midx].get("name", "")
    nm = n.get("name", "")
    if any(k in (nm+mn) for k in ["眼", "睫毛", "眉", "目", "nose", "鼻", "eye", "目", "瞳"]):
        m = world_matrix(i)
        print("node '%s' mesh='%s' origin=(%.3f,%.3f,%.3f)" % (nm, mn, m[0][3], m[1][3], m[2][3]))