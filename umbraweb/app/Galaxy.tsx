"use client";

import { useEffect, useRef } from "react";

const vertex = `#version 300 es
void main() {
  vec2 p = vec2(gl_VertexID == 1 ? 3. : -1., gl_VertexID == 2 ? 3. : -1.);
  gl_Position = vec4(p, 0., 1.);
}`;

// Transparent, zero-saturation variant with both repulsion and warp enabled.
const fragment = `#version 300 es
precision highp float;
uniform vec2 resolution, mouse;
uniform float time, depth, activeFactor, boost, reveal;
out vec4 outColor;

float hash21(vec2 p) {
  p = fract(p * vec2(123.34, 456.21));
  p += dot(p, p + 45.32);
  return fract(p.x * p.y);
}

float pulse(float x) {
  return 1. - smoothstep(0., 1., abs(2. * fract(x) - 1.));
}

float star(vec2 uv, float flare, vec2 radial, float invReach) {
  float stretch = 1. + boost * 5.;
  float along = dot(uv, radial);
  float d = sqrt(max(dot(uv, uv) - (1. - 1./(stretch*stretch)) * along * along, 1e-8));
  float m = .015 / (pow(stretch, .6) * d);
  float rays = 1. - smoothstep(0., 1., abs(uv.x * uv.y * 1000.));
  uv *= mat2(.7071, -.7071, .7071, .7071);
  rays += .3 * (1. - smoothstep(0., 1., abs(uv.x * uv.y * 1000.)));
  m += rays * flare * .3;
  m *= 1. - smoothstep(.2, 1., d * invReach);
  return m * (1. - smoothstep(.55, 1., length(uv) * invReach) * min(boost * 4., 1.));
}

float layer(vec2 uv, vec2 radial, vec2 repelAt, float scale) {
  float col = 0.;
  vec2 gv = fract(uv) - .5;
  for (int y = -1; y <= 1; y++) {
    for (int x = -1; x <= 1; x++) {
      vec2 offset = vec2(x,y);
      vec2 si = floor(uv) + offset;
      float seed = hash21(si);
      float size = fract(seed * 345.32);
      vec2 pad = vec2(pulse(seed * 34. + time / 10.), pulse(seed * 38. + time / 30.)) - .5;
      vec2 delta = gv - offset - pad;
      float moved = 0.;
      if (activeFactor > 0.) {
        vec2 away = si + .5 + pad - repelAt;
        float dist = length(away);
        float q = dist / (scale * .24);
        float cells = .1 * activeFactor * scale * exp(-q * q);
        moved = cells * inversesqrt(1. + cells * cells * 2.78);
        delta -= away * (moved / max(dist, .0001));
      }
      float gloss = abs(fract(time * .05 / (3. * seed + 1.)) * 2. - 1.);
      float flare = smoothstep(.9, 1., size) * gloss;
      float value = .2 + smoothstep(.2, 1., max(hash21(si + 1.), hash21(si + 3.)));
      float twinkle = 1. + .3 * (pulse(time + seed * 6.2831) - .5);
      col += star(delta, flare, radial, 1. / (1. - moved)) * twinkle * size * value;
    }
  }
  return col;
}

void main() {
  float angle = time * .1;
  mat2 rotation = mat2(cos(angle), -sin(angle), sin(angle), cos(angle));
  vec2 uv = rotation * (gl_FragCoord.xy - .5 * resolution) / resolution.y;
  vec2 repelAt = rotation * ((mouse - .5) * resolution) / resolution.y;
  vec2 radial = uv / max(length(uv), .0001);
  float col = 0.;
  for (int k = 0; k < 4; k++) {
    float i = float(k) / 4.;
    float z = fract(i + depth);
    float scale = mix(20., .5, z);
    float fade = z * (1. - smoothstep(.9, 1., z));
    vec2 offset = vec2(i * 453.32);
    col += layer(uv * scale + offset, radial, repelAt * scale + offset, scale) * fade;
  }
  col *= smoothstep(0., .35, reveal);
  float alpha = smoothstep(0., .3, col * 1.732);
  // Keep diffuse star edges additive over the bright hero artwork.
  outColor = vec4(1.) * (min(col, 1.) * alpha);
}`;

function start(canvas: HTMLCanvasElement) {
  const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, depth: false });
  if (!gl) return;
  const program = gl.createProgram();
  if (!program) return;
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]] as const) {
    const shader = gl.createShader(type);
    if (!shader) {
      gl.deleteProgram(program);
      return;
    }
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    console.warn("Galaxy shader unavailable", gl.getProgramInfoLog(program));
    gl.deleteProgram(program);
    return;
  }
  gl.useProgram(program);
  const uniform = (key: string) => gl.getUniformLocation(program, key);
  const u = {
    time: uniform("time"), depth: uniform("depth"), boost: uniform("boost"),
    reveal: uniform("reveal"), active: uniform("activeFactor"),
    resolution: uniform("resolution"), mouse: uniform("mouse"),
  };

  const motion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const pointer = { x: .5, y: .5, inside: false };
  let x = .5, y = .5, active = 0, time = 0, depth = 0, boost = 0;
  let reveal = motion.matches ? 1 : 0;
  let visible = false, last = 0, raf = 0;

  const frame = (now: number) => {
    raf = 0;
    const dt = last ? Math.min(.05, (now - last) / 1000) : 1 / 60;
    last = now;
    if (motion.matches) {
      reveal = 1;
      boost = active = 0;
    } else {
      reveal = Math.min(1, reveal + dt / 2.2);
      boost = Math.max(boost, (1 - reveal) ** 2 * 1.4);
      time += dt;
      depth += dt * .05 * (1 + boost * 14);
      boost *= Math.exp(-dt * 1.3);
      if (boost < .001) boost = 0;
      const follow = 1 - Math.exp(-dt / .325);
      x += (pointer.x - x) * follow;
      y += (pointer.y - y) * follow;
      active += (Number(pointer.inside) - active) * follow;
      if (active < .001) active = 0;
    }
    gl.uniform1f(u.time, time);
    gl.uniform1f(u.depth, depth);
    gl.uniform1f(u.boost, boost);
    gl.uniform1f(u.reveal, reveal);
    gl.uniform1f(u.active, active);
    gl.uniform2f(u.mouse, x, y);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
    if (!motion.matches) raf = requestAnimationFrame(frame);
  }

  const refresh = () => {
    cancelAnimationFrame(raf);
    last = 0;
    if (visible && !document.hidden) raf = requestAnimationFrame(frame);
  };
  const resize = new ResizeObserver(() => {
    const { clientWidth: w, clientHeight: h } = canvas;
    // Bound fragment work on Retina and ultrawide displays.
    const ratio = Math.min(devicePixelRatio, 2, Math.sqrt(1_400_000 / Math.max(1, w * h)));
    canvas.width = Math.max(1, Math.round(w * ratio));
    canvas.height = Math.max(1, Math.round(h * ratio));
    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.uniform2f(u.resolution, canvas.width, canvas.height);
    refresh();
  });
  const observer = new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting;
    refresh();
  });
  resize.observe(canvas);
  observer.observe(canvas);

  const move = (event: PointerEvent) => {
    if (!visible || motion.matches) return;
    const rect = canvas.getBoundingClientRect();
    pointer.x = (event.clientX - rect.left) / rect.width;
    pointer.y = 1 - (event.clientY - rect.top) / rect.height;
    pointer.inside = pointer.x >= 0 && pointer.x <= 1 && pointer.y >= 0 && pointer.y <= 1;
    if (pointer.inside && event.type === "pointerdown") boost = Math.min(1.6, boost + 1);
  };
  const leave = () => { pointer.inside = false; };
  const up = (event: PointerEvent) => { if (event.pointerType !== "mouse") leave(); };
  const events = new AbortController();
  const options = { passive: true, signal: events.signal };
  window.addEventListener("pointermove", move, options);
  window.addEventListener("pointerdown", move, options);
  window.addEventListener("pointerup", up, options);
  window.addEventListener("pointercancel", leave, options);
  document.documentElement.addEventListener("pointerleave", leave, options);
  document.addEventListener("visibilitychange", refresh, options);
  motion.addEventListener("change", refresh, options);
  return () => {
    cancelAnimationFrame(raf);
    events.abort();
    observer.disconnect();
    resize.disconnect();
    gl.useProgram(null);
    gl.deleteProgram(program);
  };
}

export default function Galaxy() {
  const ref = useRef<HTMLCanvasElement>(null);
  useEffect(() => {
    const canvas = ref.current;
    if (!canvas) return;
    let stop = start(canvas);
    const lost = (event: Event) => {
      event.preventDefault();
      stop?.();
    };
    const restore = () => { stop = start(canvas); };
    canvas.addEventListener("webglcontextlost", lost);
    canvas.addEventListener("webglcontextrestored", restore);
    return () => {
      stop?.();
      canvas.removeEventListener("webglcontextlost", lost);
      canvas.removeEventListener("webglcontextrestored", restore);
    };
  }, []);
  return <canvas ref={ref} className="galaxy-canvas" aria-hidden="true" />;
}
