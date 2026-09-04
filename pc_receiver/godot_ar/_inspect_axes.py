import json, struct, math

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
            s = sum(a[i][k]*b[k][j] for k in range(4))
            r[i][j] = s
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

name_to_idx = {}
for i, n in enumerate(nodes):
    if "name" in n:
        name_to_idx[n["name"]] = i

def fmt(v):
    return "(%+.3f,%+.3f,%+.3f)" % tuple(v)

targets = ["MCH-torso","torso","MCH-spine.001","spine_fk.001","MCH-spine","spine_fk",
           "MCH-spine.002","spine_fk.002","MCH-spine.003","spine_fk.003",
           "MCH-ROT-neck","neck","MCH-ROT-head","head",
           "ORG-spine.004","DEF-spine.004","ORG-spine.003","DEF-spine.003",
           "ORG-hip","ORG-chest","ORG-neck","ORG-head"]

for nm in targets:
    if nm not in name_to_idx:
        print("=== %s : NOT FOUND ===" % nm)
        continue
    i = name_to_idx[nm]
    p = parent.get(i, -1)
    pname = nodes[p].get("name") if p >= 0 else "-"
    m = world_matrix(i)
    ox, oy, oz = m[0][3], m[1][3], m[2][3]
    # world columns = local +X,+Y,+Z in world space
    colx = [m[0][0], m[1][0], m[2][0]]
    coly = [m[0][1], m[1][1], m[2][1]]
    colz = [m[0][2], m[1][2], m[2][2]]
    print("=== %s (node %d, parent %s) ===" % (nm, i, pname))
    print("  origin  = %s" % fmt([ox,oy,oz]))
    print("  +X(world) = %s" % fmt(colx))
    print("  +Y(world) = %s" % fmt(coly))
    print("  +Z(world) = %s" % fmt(colz))