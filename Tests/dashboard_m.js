// Optional headless logic check. Run node Tests/dashboard_m.js with Node 18+.
// The script is loaded from the same HTML file bundled into the Swift ELF.
const assert = require('node:assert/strict')
const fs = require('node:fs')
const path = require('node:path')
const vm = require('node:vm')
const html = fs.readFileSync(path.join(__dirname, '../Userland/SwiftBSD-M/dashboard.html'), 'utf8')
const script = html.match(/<script>([^]*?)<\/script>/)[1]
const settle = () => new Promise(resolve => setImmediate(resolve))

// Minimal DOM for the page's tables, charts and controls. No network or hardware.
class Element {
    constructor(text = '') {
        this.children = []
        this.style = {}
        this.textContent = text
    }
    append(child) { this.children.push(child) }
    get rows() { return this.children }
    get cells() { return this.children }
    insertCell() { const cell = new Element(); this.append(cell); return cell }
    insertRow() { return this.insertCell() }
    deleteRow() { this.children.pop() }
    setAttribute(key, value) { this[key] = String(value) }
}

async function check(host) {
    const el = {}
    for (const [, id, hidden] of html.matchAll(/id="(\w+)"( hidden)?/g)) {
        el[id] = new Element()
        el[id].hidden = !!hidden
    }
    el.fft.append(new Element()) // vertical scale precedes the 16 bands
    el.dirs.children = ['/bin', '/tmp'].map(name => new Element(name))
    el.controls.children = ['Off', 'On', 'Blink'].map(name => new Element(name))
    const data = { ms: 1000, rx: 25, tx: 38, led: 2, adc: 143, tasks: [], files: [],
                   imu: null, audio: null }
    let next, delay, fail, inflight = 0, maxInflight = 0
    const requests = []
    vm.runInNewContext(script, {
        location: {hostname: host, host},
        document: {getElementById: id => el[id], createElement: () => new Element()},
        AbortController,
        clearTimeout() {},
        setTimeout(callback, ms) {
            if (ms !== 4000) { next = callback; delay = ms }
        },
        async fetch(url, opts) {
            requests.push(url)
            maxInflight = Math.max(++inflight, maxInflight)
            await Promise.resolve()
            inflight--
            if (fail) throw Error('Disconnected')
            if (opts.method === 'POST') {
                assert.equal(opts.headers['X-SwiftBSD'], '1')
                data.led = 1
            }
            return {ok: true, json: async () => data}
        }
    })
    await settle()
    assert.equal(el.status.textContent, 'Live')
    assert.equal(delay, 950)
    data.ms += 1000
    if (host === '127.0.0.1') {
        assert(el.motion.hidden && el.sound.hidden)
        data.rx += 42
        await next()
        assert.equal(Number(el.sample.textContent), 42)
        return
    }

    assert(el.motionData.hidden && el.bands.hidden && !el.micHint.hidden && !el.imuHint.hidden)
    data.imu = [0, 0, 1000, 225000, -25000, 1000]
    await next()
    assert.equal(delay, 190)
    assert(!el.motionData.hidden && el.bands.hidden)
    assert.equal(el.angles.textContent, 'Pitch 0.0° · Roll 0.0°')
    const axis = el.axes.rows[0]
    assert.equal(axis.cells[2].textContent, '225.00')
    data.imu = [0, 1000, 0, 0, 0, 0]
    data.audio = [440, -12, -96, ...Array(14).fill(-48), 0]
    await next()
    assert.equal(el.axes.rows[0], axis)
    assert.equal(el.angles.textContent, 'Pitch 0.0° · Roll 90.0°')
    assert.match(el.pcb.style.transform, /rotateX\(90deg\)$/)
    assert(!el.bands.hidden)
    assert.equal(el.rms.textContent, '-12 dBFS RMS')
    assert.equal(el.peak.textContent, 'Peak 440 Hz')
    assert.equal(el.fft.children.length, 17)
    assert.equal(el.fft.children[1].style.height, '0%')
    assert.equal(el.fft.children[6].style.height, '50%')
    assert.equal(el.fft.children[16].style.height, '100%')
    assert.match(el.fft['aria-label'], /-96, -48/)
    data.imu = [1000, 0, 0, 0, 0, 0]
    await next()
    assert.equal(el.angles.textContent, 'Pitch -90.0° · Roll —')
    data.imu.fill(0)
    await next()
    assert.equal(el.pcb.style.visibility, 'hidden')
    data.imu = null
    await next()
    assert(!el.bands.hidden && el.motionData.hidden)
    assert(requests.every(url => url === '/api/status'))

    // A click during a status request must queue a single LED update.
    const pending = next()
    el.controls.children[1].onclick()
    await pending
    await settle()
    assert.equal(maxInflight, 1)
    assert.deepEqual(requests.slice(-3), ['/api/status', '/api/led/on', '/api/status'])
    assert.equal(el.controls.children[1]['aria-pressed'], 'true')
    fail = true
    await next()
    assert(el.bands.hidden && el.controls.children[0].disabled)
    assert.equal(delay, 2000)
    fail = false
    data.audio = null
    data.files = [{path: '/tmp/foo', size: 7}]
    await next()
    assert.equal(el.status.textContent, 'Live')
    assert.equal(delay, 950)
    el.dirs.children[1].onclick()
    assert.equal(el.files.rows[0].cells[0].textContent, 'foo')
}

Promise.all([check('192.168.7.2'), check('127.0.0.1')]).then(() => {
    console.log('SwiftBSD-M dashboard sensor states, tilt, spectrum, polling and recovery passed')
})
