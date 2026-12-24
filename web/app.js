import * as MB from './mediabunny.min.mjs'
import { createEngine } from './engine.js'
const $ = i => document.getElementById(i), F = $('panel').elements
const SL = [['strength', 'AI strength'], ['recover', 'Keep original detail'], ['sharpen', 'Sharpen'], ['clarity', 'Clarity'], ['vibrance', 'Vibrance'], ['grain', 'Film grain']]
const PR = { 'Instagram Reel': { engine: 'detail', best: false, lock: true, size: 'reel', strength: .5, recover: .8, sharpen: .35, clarity: .1, vibrance: 0, grain: 0 }, '4K Enhance': { engine: 'detail', best: false, lock: false, size: '2160', strength: .85, recover: .6, sharpen: .35, clarity: .15, vibrance: 0, grain: .08 },
  'Fix low quality': { engine: 'detail', best: false, lock: false, size: '1080', strength: 1, recover: .1, sharpen: .3, clarity: .15, vibrance: 0, grain: .06 }, 'Turbo': { engine: 'turbo', best: false, lock: false, size: '2160', strength: 1, recover: 0, sharpen: .6, clarity: .15, vibrance: 0, grain: .05 } }
$('sliders').innerHTML = SL.map(([k, t]) => `<label class="sl"><span>${t}</span><input type="range" name="${k}" min="0" max="1" step="0.01"><output></output></label>`).join('')
const get = () => ({ engine: F.engine.value, best: F.best.checked, lock: F.lock.checked, size: F.size.value, ...Object.fromEntries(SL.map(([k]) => [k, +F[k].value])) })
function show() { const s = get(); for (const [k] of SL) F[k].nextElementSibling.value = Math.round(s[k] * 100); for (const b of $('presets').children) b.setAttribute('aria-pressed', JSON.stringify(PR[b.textContent]) == JSON.stringify(s))
  for (const k of ['strength', 'recover', 'best']) F[k].disabled = s.engine == 'turbo' || busy; $('reelnote').hidden = s.size != 'reel'; if (clip) { const [w, h] = outSize(); $('dims').textContent = `${clip.w}×${clip.h} → ${w}×${h}` } }
function put(p) { for (const k in p) k == 'best' || k == 'lock' ? F[k].checked = p[k] : F[k].value = p[k]; show(); preview() }
for (const n in PR) { const b = document.createElement('button'); b.type = 'button'; b.textContent = n; b.onclick = () => put(PR[n]); $('presets').append(b) }
let clip, busy = false, eng, job, split = .5, timer, gen = 0
const engine = () => eng ??= createEngine().catch(e => { eng = null; throw e })
const say = t => { $('msg').hidden = !t; $('msg').textContent = t || '' }
const why = e => e.message == 'nogpu' ? 'This browser has no WebGPU. Use a current version of Chrome, Edge or Safari.' : e.message || String(e)
const mmss = s => `${s / 60 | 0}:${String(Math.round(s) % 60).padStart(2, '0')}`
function outSize() { const reel = F.size.value == 'reel', z = reel ? 1080 : +F.size.value, k = Math.min(z ? z / Math.min(clip.w, clip.h) : 1, (reel ? 1920 : 7680) / Math.max(clip.w, clip.h)); return [Math.round(clip.w * k / 2) * 2, Math.round(clip.h * k / 2) * 2] }
async function open(file) { if (!file || busy) return; say('Opening video'); $('save').hidden = true
  try { const input = new MB.Input({ source: new MB.BlobSource(file), formats: MB.ALL_FORMATS }), v = await input.getPrimaryVideoTrack(); if (!v) throw new Error('This file has no video in it.')
    if (!await v.canDecode()) throw new Error('This browser cannot read this video format. Try an H.264 MP4 file.')
    const st = await v.computePacketStats(120); clip = { file, v, sink: new MB.VideoSampleSink(v), w: await v.getDisplayWidth(), h: await v.getDisplayHeight(), fps: st.averagePacketRate || 30, dur: await v.computeDuration() }
    $('drop').hidden = true; for (const i of ['view', 'bar']) $(i).hidden = false; document.querySelectorAll('.tag').forEach(t => t.hidden = false); $('time').max = clip.dur; $('time').value = clip.dur * .3; $('export').disabled = false; show(); preview()
  } catch (e) { say(why(e)) } }
const src = new OffscreenCanvas(2, 2), sctx = src.getContext('2d', { alpha: false })
function grab(sample) { if (src.width != clip.w || src.height != clip.h) { src.width = clip.w; src.height = clip.h } sample.draw(sctx, 0, 0, clip.w, clip.h) }
function preview() { if (!clip || busy) return; const me = ++gen; clearTimeout(timer); $('clock').textContent = `${mmss(+$('time').value)} / ${mmss(clip.dur)}`
  timer = setTimeout(() => lock(async () => { if (me != gen || busy) return; say('Updating preview')
    try { const E = await engine(), s = await clip.sink.getSample(+$('time').value); if (!s) throw new Error('No frame at this time.'); grab(s); s.close(); const [w, h] = outSize(), a = $('after'), b = $('before'); for (const c of [a, b]) if (c.width != w || c.height != h) { c.width = w; c.height = h }
      const x = b.getContext('2d'); x.imageSmoothingQuality = 'high'; x.drawImage(src, 0, 0, w, h); await E.run(src, a, get()); fit(); say('') } catch (e) { say(why(e)) } }), 180) }
let chain = Promise.resolve(); const lock = f => chain = chain.then(f, f)
function fit() { const V = $('view').getBoundingClientRect(), a = $('after'), k = Math.min(V.width / a.width, V.height / a.height) * .96, w = a.width * k, h = a.height * k, l = (V.width - w) / 2; for (const c of [a, $('before')]) { c.style.width = w + 'px'; c.style.height = h + 'px' } $('line').style.left = l + w * split + 'px'; a.style.clipPath = `inset(0 0 0 ${split * 100}%)`; $('line').setAttribute('aria-valuenow', Math.round(split * 100)) }
const move = e => { const r = $('after').getBoundingClientRect(); split = Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)); fit() }
$('view').onpointerdown = e => { $('view').setPointerCapture(e.pointerId); move(e); $('view').onpointermove = move }; $('view').onpointerup = $('view').onpointercancel = () => $('view').onpointermove = null
$('line').onkeydown = e => { const d = { ArrowLeft: -.05, ArrowRight: .05 }[e.key]; if (d) { split = Math.min(1, Math.max(0, split + d)); fit(); e.preventDefault() } }
addEventListener('resize', () => clip && fit())
$('file').onchange = e => { open(e.target.files[0]); e.target.value = '' }; $('change').onclick = () => $('file').click(); $('time').oninput = preview; $('panel').oninput = () => { show(); preview() }
addEventListener('dragover', e => { e.preventDefault(); $('stage').classList.add('over') }); addEventListener('dragleave', () => $('stage').classList.remove('over')); addEventListener('drop', e => { e.preventDefault(); $('stage').classList.remove('over'); open(e.dataTransfer.files[0]) })
addEventListener('beforeunload', e => { if (busy) e.preventDefault() })
// Meta's published Reels limits: at most 1920 pixels, 25 Mb/s, 300 MB, a constant 23 to 60 fps, H.264 or HEVC.
const RATES = [24000 / 1001, 24, 25, 30000 / 1001, 30, 50, 60000 / 1001, 60], reelRate = f => f < 23 ? 30 : RATES.reduce((a, b) => Math.abs(b - f) < Math.abs(a - f) ? b : a)
// A canvas labels its frames sRGB. Ordinary BT.709 video gets its own label back, or colour-managed players would show different contrast.
let keepTag = true, px, yuv
async function tagged(cv, f, s) { const t = f.colorSpace?.transfer; if (!keepTag || s.engine == 'turbo' && s.size != 'reel' || t && t != 'bt709' && t != 'smpte170m') return cv
  try { const v = new VideoFrame(cv, { timestamp: 0, alpha: 'discard' }), w = v.codedWidth, h = v.codedHeight, n = v.allocationSize(), fmt = v.format; if (!/^(RGB|BGR)[AX]$/.test(fmt)) { v.close(); keepTag = false; return cv }
    if (px?.byteLength != n) px = new Uint8Array(n); const [{ offset, stride }] = await v.copyTo(px); v.close(); const R = fmt[0] == 'R' ? 0 : 2, B = 2 - R, N = w * h, cw = w >> 1; if (yuv?.length != N * 1.5) yuv = new Uint8Array(N * 1.5)
    for (let y = 0, o = 0; y < h; y++) for (let p = offset + y * stride, e = p + w * 4; p < e; p += 4) yuv[o++] = 16.5 + .18258588 * px[p + R] + .61423059 * px[p + 1] + .06200706 * px[p + B]
    for (let y = 0, o = N; y < h; y += 2) for (let x = 0; x < w; x += 2, o++) { let r = 0, g = 0, b = 0; for (let k = 0, p = offset + y * stride + x * 4; k < 2; k++, p += stride) { const l = x ? p - 4 : p; r += px[l + R] + 2 * px[p + R] + px[p + 4 + R]; g += px[l + 1] + 2 * px[p + 1] + px[p + 5]; b += px[l + B] + 2 * px[p + B] + px[p + 4 + B] }
      yuv[o] = 128.5 + (-.10064373 * r - .33857195 * g + .43921569 * b) / 8; yuv[o + N / 4] = 128.5 + (.43921569 * r - .39894216 * g - .04027352 * b) / 8 }
    return new MB.VideoSample(new VideoFrame(yuv, { format: 'I420', codedWidth: w, codedHeight: h, colorSpace: { primaries: 'bt709', transfer: 'bt709', matrix: 'bt709', fullRange: false }, timestamp: Math.round(f.timestamp * 1e6), duration: Math.round(f.duration * 1e6) || undefined })) } catch (e) { console.warn(e); keepTag = false; return cv } }
async function run() { const s = get(), reel = s.size == 'reel', fps = reel ? reelRate(clip.fps) : clip.fps, [w, h] = outSize(), E = await engine(), rate = reel ? Math.round(Math.min(20e6, 285e6 * 8 / Math.max(1, clip.dur) - 256e3)) : Math.round(w * h * 30 * (Math.min(60, clip.fps) / 30) ** .7 * .16)
  let codec; for (const c of reel ? ['avc', 'hevc'] : ['hevc', 'avc', 'av1', 'vp9']) if (await MB.canEncodeVideo(c, { width: w, height: h, quality: new MB.Quality({ bitrate: rate }) })) { codec = c; break }
  if (!codec) throw new Error('This device cannot save video at this size. Choose Full HD.')
  const target = new MB.BufferTarget(), output = new MB.Output({ format: new MB.Mp4OutputFormat({ fastStart: 'in-memory' }), target }), cv = new OffscreenCanvas(w, h), t0 = performance.now(); let n = 0; const total = Math.max(1, clip.dur * fps)
  job = await MB.Conversion.init({ input: new MB.Input({ source: new MB.BlobSource(clip.file), formats: MB.ALL_FORMATS }), output, tracks: 'primary', video: { codec, quality: new MB.Quality({ bitrate: rate }), allowTransformationMetadata: false, ...(reel ? { frameRate: fps, keyFrameInterval: 2 } : {}), processedWidth: w, processedHeight: h, process: async f => { if (!busy) return null
    grab(f); await E.run(src, cv, s); n++; const sp = n / ((performance.now() - t0) / 1000), left = (total - n) / sp; $('prog').firstChild.value = Math.min(1, n / total); $('eta').textContent = `${Math.min(100, n / total * 100) | 0}%, ${sp.toFixed(1)} frames/s, ${mmss(Math.max(0, left))} left`; return tagged(cv, f, s) } } })
  if (!job.isValid) throw new Error('This video cannot be converted in this browser.')
  await job.execute(); return { blob: new Blob([target.buffer], { type: 'video/mp4' }), n, codec, w, h, sec: (performance.now() - t0) / 1000 } }
$('export').onclick = async () => { if (busy) { busy = false; job?.cancel(); return } busy = true; gen++; $('export').textContent = 'Cancel'; $('save').hidden = true; $('prog').hidden = false; $('prog').firstChild.value = 0; $('eta').textContent = 'Loading AI model'; say(''); for (const e of F) if (e.id != 'export') e.disabled = true
  let lockScreen; try { lockScreen = await navigator.wakeLock?.request('screen') } catch {}
  await lock(async () => { try { const r = await run(); window.lastExport = r; const a = $('save'); if (a.href) URL.revokeObjectURL(a.href); a.href = URL.createObjectURL(r.blob); a.download = clip.file.name.replace(/\.[^.]+$/, '') + `_Nikhar_${F.size.value == 'reel' ? 'Instagram' : r.w + 'x' + r.h}.mp4`; a.hidden = false; $('dims').textContent = `Done in ${mmss(r.sec)}. ${(r.blob.size / 1e6).toFixed(1)} MB` } catch (e) { if (busy) { console.error(e); say(why(e)) } } })
  lockScreen?.release(); const done = !$('save').hidden; busy = false; $('export').textContent = 'Export video'; $('prog').hidden = true; for (const e of F) e.disabled = false; const d = $('dims').textContent; show(); if (done) $('dims').textContent = d }
put(PR['Instagram Reel'])
