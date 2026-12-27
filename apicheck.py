"""usage: apicheck.py <apk> <android-all.jar>...  -- lists every call and field in the app's dex files that a version of Android does not have."""
import struct, sys, zipfile, functools

def dex_refs(d):
    u4 = lambda o: struct.unpack_from('<I', d, o)[0]; u2 = lambda o: struct.unpack_from('<H', d, o)[0]
    n_str, o_str, n_type, o_type, n_proto, o_proto, n_field, o_field, n_meth, o_meth, n_cls, o_cls = struct.unpack_from('<12I', d, 56)
    def string(i):
        o = u4(o_str + 4 * i)
        while d[o] & 0x80: o += 1
        o += 1; e = d.index(0, o); return d[o:e].decode('utf-8', 'surrogatepass')
    typ = lambda i: string(u4(o_type + 4 * i))
    def proto(i):
        ret = typ(u4(o_proto + 12 * i + 4)); po = u4(o_proto + 12 * i + 8); ps = []
        if po: ps = [typ(u2(po + 4 + 2 * k)) for k in range(u4(po))]
        return '(' + ''.join(ps) + ')' + ret
    own = {typ(u4(o_cls + 32 * i)) for i in range(n_cls)}
    methods = {(typ(u2(o_meth + 8 * i)), string(u4(o_meth + 8 * i + 4)), proto(u2(o_meth + 8 * i + 2))) for i in range(n_meth)}
    fields = {(typ(u2(o_field + 8 * i)), string(u4(o_field + 8 * i + 4)), typ(u2(o_field + 8 * i + 2))) for i in range(n_field)}
    types = {typ(i) for i in range(n_type)}
    return own, methods, fields, types

def parse_class(b):
    n = struct.unpack_from('>H', b, 8)[0]; o = 10; cp = [None] * n; i = 1
    while i < n:
        t = b[o]
        if t == 1: l = struct.unpack_from('>H', b, o + 1)[0]; cp[i] = b[o + 3:o + 3 + l].decode('utf-8', 'surrogatepass'); o += 3 + l
        elif t in (3, 4, 9, 10, 11, 12, 17, 18): cp[i] = None; o += 5
        elif t in (5, 6): o += 9; i += 1
        elif t in (7, 8, 16, 19, 20): cp[i] = struct.unpack_from('>H', b, o + 1)[0]; o += 3
        elif t == 15: o += 4
        else: raise ValueError(t)
        i += 1
    _, this, sup, ni = struct.unpack_from('>4H', b, o); o += 8
    name = lambda k: cp[cp[k]] if k else None
    interfaces = [name(struct.unpack_from('>H', b, o + 2 * k)[0]) for k in range(ni)]; o += 2 * ni
    members = []
    for _ in range(2):
        cnt = struct.unpack_from('>H', b, o)[0]; o += 2; got = set()
        for _ in range(cnt):
            _, nm, ds, na = struct.unpack_from('>4H', b, o); o += 8; got.add((cp[nm], cp[ds]))
            for _ in range(na): o += 6 + struct.unpack_from('>I', b, o + 2)[0]
        members.append(got)
    return name(sup), interfaces, members[0], members[1]

class Android:
    def __init__(self, path): self.z = zipfile.ZipFile(path); self.names = set(self.z.namelist())
    @functools.lru_cache(None)
    def cls(self, name): return parse_class(self.z.read(name + '.class')) if name + '.class' in self.names else None
    def has(self, owner, member, desc, kind):
        c = self.cls(owner)
        if c is None: return None
        if (member, desc) in c[3 if kind == 'm' else 2]: return True
        if kind == 'm' and owner in ('java/lang/invoke/MethodHandle', 'java/lang/invoke/VarHandle'): return True
        parents = [p for p in [c[0], *c[1]] if p]
        if not c[0] and owner != 'java/lang/Object': parents.append('java/lang/Object')
        return any(self.has(p, member, desc, kind) for p in parents)

apk = zipfile.ZipFile(sys.argv[1]); own, methods, fields, types = set(), set(), set(), set()
for n in apk.namelist():
    if n.startswith('classes') and n.endswith('.dex'):
        for all_, new in zip((own, methods, fields, types), dex_refs(apk.read(n))): all_ |= new
outside = lambda t: t.startswith('L') and t not in own
missing = {}
for jar in sys.argv[2:]:
    a = Android(jar); label = jar.split('android-')[-1].split('/')[0]
    for t in types:
        t2 = t.lstrip('[')
        if outside(t2) and a.cls(t2[1:-1]) is None: missing.setdefault('class ' + t2[1:-1], []).append(label)
    for kind, refs in (('m', methods), ('f', fields)):
        for owner, name, desc in refs:
            if owner.startswith('['): owner = 'Ljava/lang/Object;'
            if outside(owner) and a.has(owner[1:-1], name, desc, kind) is False: missing.setdefault(f'{owner[1:-1]}.{name}{desc}', []).append(label)
print(len([m for m in methods if outside(m[0])]), 'outside calls checked,', len(missing), 'missing somewhere')
for k in sorted(missing): print('  missing on', ','.join(missing[k]), ':', k)
