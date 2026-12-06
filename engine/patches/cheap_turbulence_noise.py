"""Swap the emitted turbulence noise for a cheaper value noise (gated).

The gradient form below evaluates 16 corners as vec4 gradients (4 dots + fract
each), and curl_3d calls it 18 times: every turbulence shader therefore carries
~288 inlined gradient evaluations. On Maleoon 935 vkCreateComputePipelines needs
1.09 s per such shader (50 of them in a cold sweep = 56 s of stutter), while a
shader of the same size without turbulence compiles in 0.5-7 ms.

The value-noise form keeps the same 4D lattice, the same domain rotation, the
same curl construction and the same output range (-1..1); only the per-corner
"gradient vector" is replaced by a scalar hash. The pattern changes, the class of
motion does not. rendering/particles/cheap_turbulence_noise=false restores the
upstream code.
"""
from pathlib import Path

SRC = Path("D:/py/Hsts1/build/engine-src/scene/resources/particle_process_material.cpp")

START = '\t\tcode += "vec4 hsl_grad(vec4 p) {\\n";'
END = '\t\tcode += "// Curl 3D and three-noise function with friendly permission by Isaac Cohen.\\n";'

VALUE = r'''		const bool _hsl_cheap_noise = bool(GLOBAL_DEF("rendering/particles/cheap_turbulence_noise", true));
		if (_hsl_cheap_noise) {
			// Scalar-hash 4D value noise. Same lattice, rotation, quintic fade and
			// range as the gradient form; 16 corners become 16 hashes instead of 16
			// vec4 gradients. See engine/patches/cheap_turbulence_noise.py.
			code += "float hsl_hash(vec4 p) {\n";
			code += "	p = fract(p * vec4(0.1031, 0.1030, 0.0973, 0.1099));\n";
			code += "	p += dot(p, p.wzxy + 33.33);\n";
			code += "	return fract((p.x + p.y) * (p.z + p.w)) * 2.0 - 1.0;\n";
			code += "}\n\n";

			code += "float hsl_noise(vec4 coord) {\n";
			code += "	// Domain rotation to improve the look of XYZ slices + animation patterns.\n";
			code += "	coord = vec4(\n";
			code += "			coord.xyz + dot(coord, vec4(vec3(-0.1666667), -0.5)),\n";
			code += "			dot(coord, vec4(0.5)));\n\n";
			code += "	vec4 base = floor(coord), delta = coord - base;\n";
			code += "	vec4 fade = delta * delta * delta * (10.0 + delta * (-15.0 + delta * 6.0));\n\n";
			code += "	float n0 = mix(hsl_hash(base + vec4(0.0, 0.0, 0.0, 0.0)), hsl_hash(base + vec4(1.0, 0.0, 0.0, 0.0)), fade.x);\n";
			code += "	float n1 = mix(hsl_hash(base + vec4(0.0, 1.0, 0.0, 0.0)), hsl_hash(base + vec4(1.0, 1.0, 0.0, 0.0)), fade.x);\n";
			code += "	float n2 = mix(hsl_hash(base + vec4(0.0, 0.0, 1.0, 0.0)), hsl_hash(base + vec4(1.0, 0.0, 1.0, 0.0)), fade.x);\n";
			code += "	float n3 = mix(hsl_hash(base + vec4(0.0, 1.0, 1.0, 0.0)), hsl_hash(base + vec4(1.0, 1.0, 1.0, 0.0)), fade.x);\n";
			code += "	float n4 = mix(hsl_hash(base + vec4(0.0, 0.0, 0.0, 1.0)), hsl_hash(base + vec4(1.0, 0.0, 0.0, 1.0)), fade.x);\n";
			code += "	float n5 = mix(hsl_hash(base + vec4(0.0, 1.0, 0.0, 1.0)), hsl_hash(base + vec4(1.0, 1.0, 0.0, 1.0)), fade.x);\n";
			code += "	float n6 = mix(hsl_hash(base + vec4(0.0, 0.0, 1.0, 1.0)), hsl_hash(base + vec4(1.0, 0.0, 1.0, 1.0)), fade.x);\n";
			code += "	float n7 = mix(hsl_hash(base + vec4(0.0, 1.0, 1.0, 1.0)), hsl_hash(base + vec4(1.0, 1.0, 1.0, 1.0)), fade.x);\n\n";
			code += "	vec2 m0 = mix(vec2(n0, n1), vec2(n2, n3), fade.y);\n";
			code += "	vec2 m1 = mix(vec2(n4, n5), vec2(n6, n7), fade.y);\n";
			code += "	return mix(mix(m0.x, m0.y, fade.z), mix(m1.x, m1.y, fade.z), fade.w);\n";
			code += "}\n\n";
		} else {
'''

s = SRC.read_text(encoding="utf-8", errors="surrogateescape")
i = s.find(START)
j = s.find(END)
assert i > 0 and j > i, (i, j)

existing = s[i:j]
# indent the upstream emission by one tab and close the else branch
indented = "".join("\t" + line if line.strip() else line for line in existing.splitlines(keepends=True))
s = s[:i] + VALUE + indented + "\t\t}\n\n" + s[j:]
SRC.write_text(s, encoding="utf-8", errors="surrogateescape")
print("emitted value-noise variant, gated by rendering/particles/cheap_turbulence_noise")
