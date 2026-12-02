/*
=====================================================================
 THE FLY - simplified swarm controller (v5)

 Three macro controls:
   spread       0..1   tight cloud  <->  scattered cloud
   energy       0..1   calm  <->  excited
                       (mean speed, manoeuvre rate, strength of bursts)
   nervousness  0..1   independent flies  <->  manoeuvres spread as cascades
 + one event:   scare  (one-off shock that excites all flies at once)
 + path of the swarm through the room: homeAmp, homePeriod

 Under the hood (unchanged from the excitable-oscillator version):
   - continuous layer: damped particle + coloured noise + spring to a moving "home"
     + short-range repulsion  (smooth flight)
   - discrete layer: each fly has a hidden excitation u (noisy integrate-and-fire);
     at u >= 1 the fly makes a saccade (sharp turn + speed burst); a saccade excites
     nearby flies (pulse coupling), so manoeuvres can spread as cascades
   - the base drive is lowered automatically by the amount of excitation the swarm
     gives itself, so "energy" sets the manoeuvre rate regardless of density or
     nervousness

 Field: 1.40 x 2.00 m (as in the Max analysis). Positions are sent to Max normalised
 to 0..1, with Y flipped (1 - y) to match the Max patch.

 Everything you normally do not need to touch is in the CONFIG section of block 2.

 Run the blocks in order (cursor inside the parentheses, Cmd/Ctrl+Enter):
   BLOCK 0 boot | BLOCK 1 SynthDefs | BLOCK 2 engine + analysis + OSC | BLOCK 3 window
=====================================================================
*/


// ------------------------------------------------------------------
// BLOCK 0
// ------------------------------------------------------------------
(
s.options.memSize = 262144;
s.options.numWireBufs = 512;
s.boot;
)


// ------------------------------------------------------------------
// BLOCK 1: test sound (rough imitation of the Max synthesis, for listening only)
//   two detuned "wings", +6 Hz per m/s, pink -> white noise up to 1.5 m/s
// ------------------------------------------------------------------
(
SynthDef(\flyTest2, { |out = 0, f0 = 190, pan = 0, amp = 0.02, speed = 0|
    var sp = Lag.kr(speed, 0.1);
    var f = (f0 * (1 + LFNoise1.kr(0.3, 0.05))) + (6 * sp);
    var wings = Saw.ar([f, f * 1.008]);
    var mixv = ((sp / 1.5).clip(0, 1) * 2) - 1;
    var air = XFade2.ar(PinkNoise.ar, WhiteNoise.ar, mixv) * (0.1 + (sp.clip(0, 1.5) * 0.3));
    var sig = (RLPF.ar(Mix.ar(wings), (f * 6).clip(200, 8000), 0.5) * 0.5) + (HPF.ar(air, 800) * 0.4);
    Out.ar(out, Pan2.ar(sig * amp, Lag.kr(pan, 0.03)));
}).add;

SynthDef(\flyLimit, {
    var sig = In.ar(0, 2);
    sig = sig.collect { |ch| Select.ar(CheckBadValues.ar(ch, 0, 0) > 0, [ch, DC.ar(0)]) };
    ReplaceOut.ar(0, Limiter.ar(sig, 0.7, 0.01));
}).add;
)


// ------------------------------------------------------------------
// BLOCK 2: engine, Max-analysis emulator, OSC, test sound
// ------------------------------------------------------------------
(
// ===================== CONFIG =====================
~nMax = 50;                  // fly IDs 1..50 are fixed
~nActive = 50;               // how many flies are alive right now
~dt = 0.01;                  // 100 Hz, as expected by Max
~fieldW = 1.4;               // X: field width in metres
~fieldD = 2.0;               // Y: field depth in metres

~cfg = (
    damp: 2.0,               // friction (1/s): how quickly a fly forgets its velocity
    tau: 0.4,                // correlation time of the flight noise (s): longer = longer smooth swoops
    sep: 1.0,                // repulsion strength between close flies (m/s^2)
    sepR: 0.08,              // repulsion radius (m)
    noise: 0.25,             // irregularity of manoeuvre timing (noise of the excitation u)
    range: 0.35,             // reach of the manoeuvre coupling between flies (m)
    refractory: 0.3,         // rest time after a saccade (s)
    wallM: 0.10,             // soft wall margin (m)
    kWall: 80,               // soft wall stiffness
    glide: 1.5,              // seconds the swarm needs to follow a macro change
    scareAmt: 0.6,           // how much a scare adds to every fly's excitation
    autoSpeed: true,         // regulator holding the mean speed at the energy target
    jitterMs: 0,             // test: emulate uneven packet arrival times in Max (ms)
    level: 4                 // loudness of the test sound
);

// OSC output to Max: set to the IP of the computer running Max and the port of [udpreceive]
~oscOn = false;
~maxAddr = NetAddr("127.0.0.1", 9000);
// ==================================================

~home = [~fieldW / 2, ~fieldD / 2];
~ph = 0;
~sigF = 0.5;                 // amplitude of the flight noise (m/s^2), set by the speed regulator
~jprev = 0;
~vmean = 0.22;  ~vmax = 0;  ~crossRate = 0.36;
~cx = ~fieldW / 2;  ~cy = ~fieldD / 2;  ~rms = 0;
~frame = 0;  ~nanCount = 0;  ~errCount = 0;
~fh = Array.fill(10, 0);     // ring buffer: fires during the last 0.1 s
~fi = 0;  ~casc = 0;  ~cascMax = 0;  ~fireRate = 0.36;
~neff = 20;                  // effective number of neighbours a fly can excite (estimated live)
~attractors = List.new;      // [x, y, strength], normalised 0..1; strength < 0 = repulsion

~resetState = { |spread = 0.15|
    ~px = Array.fill(~nMax, { (~fieldW / 2) + 0.gauss(spread) }).clip(0, ~fieldW);
    ~py = Array.fill(~nMax, { (~fieldD / 2) + 0.gauss(spread) }).clip(0, ~fieldD);
    ~vx = Array.fill(~nMax, 0.0);
    ~vy = Array.fill(~nMax, 0.0);
    ~ex = Array.fill(~nMax, 0.0);
    ~ey = Array.fill(~nMax, 0.0);
    ~speed = Array.fill(~nMax, 0.0);
    ~flash = Array.fill(~nMax, 0.0);
    ~u  = Array.fill(~nMax, { 1.0.rand });     // excitation (random phases: no synchrony at start)
    ~rf = Array.fill(~nMax, 0.0);              // refractory timers
    // state of the Max-analysis emulator
    ~qx = ~px.copy;  ~qy = ~py.copy;
    ~dxp = Array.fill(~nMax, 0.0);
    ~dyp = Array.fill(~nMax, 0.0);
    ~vp  = Array.fill(~nMax, 0.0);
    ~armed = Array.fill(~nMax, true);
};
~resetState.value;

// --------------------------- macros ---------------------------
~macro = (spread: 0.6, energy: 0.5, nervous: 0.25);
~tgt = (pull: 1.0, speed: 0.22, rate: 0.35, kick: 0.25, coupling: 0.01, homeAmp: 0.0, homePeriod: 20);

~applyMacros = {
    var sp = ~macro[\spread], en = ~macro[\energy], nv = ~macro[\nervous];
    ~tgt[\pull]     = sp.linexp(0, 1, 6.0, 0.3);     // spring to the swarm centre: tight -> scattered
    ~tgt[\speed]    = en.linexp(0, 1, 0.1, 0.5);     // mean flight speed in m/s
    ~tgt[\rate]     = en.linexp(0, 1, 0.1, 1.2);     // wanted manoeuvres per fly per second
    ~tgt[\kick]     = en.linlin(0, 1, 0.1, 0.4);     // mean speed burst of a saccade in m/s
    ~tgt[\coupling] = nv.linlin(0, 1, 0, 0.04);      // how strongly a saccade excites its neighbours
};
~applyMacros.value;
~p = ~tgt.copy;              // current values (follow ~tgt smoothly)

~setMacro = { |key, val, sync = true|
    ~macro[key] = val.clip(0, 1);
    ~applyMacros.value;
    if(sync) { { ~syncSliders.value }.defer };
};
~setMacros = { |sp, en, nv|
    ~macro[\spread] = sp;  ~macro[\energy] = en;  ~macro[\nervous] = nv;
    ~applyMacros.value;
    { ~syncSliders.value }.defer;
};

// presets = just three macro values
~presets = (
    normal:    [0.6, 0.5, 0.25],
    calm:      [0.5, 0.15, 0.1],
    dense:     [0.05, 0.5, 0.25],
    scattered: [0.95, 0.5, 0.25],
    panic:     [0.6, 0.9, 0.8]
);
~preset = { |name| ~setMacros.(*~presets[name]) };

// scare: a one-off shock that excites every fly at once
~scare = { ~u = ~u + ~cfg[\scareAmt] };

// number of flies: new flies appear near the centre of the cloud
~setN = { |n|
    var old = ~nActive;
    n = n.asInteger.clip(1, ~nMax);
    if(n > old) {
        (n - old).do { |k|
            var i = old + k;
            ~px[i] = (~cx + 0.gauss(0.05)).clip(0, ~fieldW);
            ~py[i] = (~cy + 0.gauss(0.05)).clip(0, ~fieldD);
            ~vx[i] = 0.0;  ~vy[i] = 0.0;
            ~u[i] = 0.5.rand;  ~rf[i] = 0.0;
            ~qx[i] = ~px[i];  ~qy[i] = ~py[i];
            ~dxp[i] = 0.0;  ~dyp[i] = 0.0;  ~vp[i] = 0.0;
            ~armed[i] = true;
        };
    };
    ~nActive = n;
};

// effective number of neighbours: mean over flies of the summed coupling weights
~calcNeff = {
    var na = ~nActive, rg = 2 * ~cfg[\range] * ~cfg[\range], sum = 0;
    if(na > 1) {
        na.do { |i|
            ((na - 1) - i).do { |k|
                var j, dx, dy;
                j = i + 1 + k;
                dx = ~px[i] - ~px[j];
                dy = ~py[i] - ~py[j];
                sum = sum + exp(((dx * dx) + (dy * dy)).neg / rg);
            };
        };
        ~neff = ~neff + (((2 * sum / na) - ~neff) * 0.3);
    };
};

// ------------------------------------------------------------------
// Emulator of the Max movement analysis (from positions only, 100 Hz, no smoothing)
//   v = |step| / dt ;  a = (v - v_prev) / dt ;  angle between the last two steps
//   T: 0 up to 12 deg, linear to 1 at 30 deg (only if v >= 0.05 m/s)
//   A: 0 up to 3 m/s^2, linear to 1 at 7
//   M: ASSUMPTION M = 1 - (1-T)(1-A)  (exact formula still to be confirmed)
//   trigger: M > 0.9, re-armed only after M < 0.15
// ------------------------------------------------------------------
~analyze = { |dt|
    var na = ~nActive, jit, dtm, ddx, ddy, dd, v, acc, dot, crs, ang, tt, aa, mm, ev = 0;
    jit = if(~cfg[\jitterMs] > 0) { ~cfg[\jitterMs] * 0.001 * rrand(-1.0, 1.0) } { 0 };
    dtm = (dt + jit - ~jprev).max(dt * 0.2);
    ~jprev = jit;
    na.do { |i|
        ddx = ~px[i] - ~qx[i];
        ddy = ~py[i] - ~qy[i];
        dd = hypot(ddx, ddy);
        v = dd / dtm;
        acc = (v - ~vp[i]) / dtm;
        dot = (ddx * ~dxp[i]) + (ddy * ~dyp[i]);
        crs = (~dxp[i] * ddy) - (~dyp[i] * ddx);
        ang = if((dd > 1e-9) and: { hypot(~dxp[i], ~dyp[i]) > 1e-9 }) { atan2(crs, dot) } { 0 };
        tt = if(v >= 0.05) { ((ang.abs.raddeg - 12) / 18).clip(0, 1) } { 0 };
        aa = ((acc.abs - 3) / 4).clip(0, 1);
        mm = 1 - ((1 - tt) * (1 - aa));
        if(~armed[i] and: { mm > 0.9 }) {
            ~armed[i] = false;
            ev = ev + 1;
            ~flash[i] = 1;
        };
        if(mm < 0.15) { ~armed[i] = true };
        ~qx[i] = ~px[i];   ~qy[i] = ~py[i];
        ~dxp[i] = ddx;     ~dyp[i] = ddy;
        ~vp[i] = v;
    };
    ~crossRate = ~crossRate + (((ev / (na * dt)) - ~crossRate) * (dt / 20));
};

// ------------------------------------------------------------------
// One step of the dynamics
// ------------------------------------------------------------------
~step = { |dt|
    var na = ~nActive, cf = ~cfg, sr = cf[\sepR], sd = dt.sqrt;
    var ax, ay, hx, hy, a, sg, chk, xs, ys, act, fired, kk, rg, drive;

    // macros -> current parameters (smooth)
    ~tgt.keysValuesDo { |key, v|
        ~p[key] = ~p[key] + ((v - ~p[key]) * min(1, dt / cf[\glide]));
    };

    // path of the swarm's home point through the room (Lissajous curve)
    ~ph = ~ph + (dt * 2pi / ~p[\homePeriod]);
    hx = (~fieldW / 2) + (~p[\homeAmp] * sin(~ph));
    hy = (~fieldD / 2) + (~p[\homeAmp] * 1.1 * sin((~ph * 1.5) + 0.5));
    ~home = [hx, hy];

    // regulator: hold the mean speed at the energy target
    if(cf[\autoSpeed]) {
        ~sigF = (~sigF * exp(0.4 * dt * (~p[\speed] / ~vmean.max(0.01)).log)).clip(0.02, 8);
    };

    // coloured noise (Ornstein-Uhlenbeck, exact discretisation)
    a = exp(dt.neg / cf[\tau]);
    sg = ~sigF * (1 - (a * a)).sqrt;
    ~ex = (a * ~ex) + (sg * Array.fill(~nMax, { 0.gauss(1.0) }));
    ~ey = (a * ~ey) + (sg * Array.fill(~nMax, { 0.gauss(1.0) }));

    // forces: spring to home, friction, noise, soft walls
    ax = (~p[\pull] * (hx - ~px)) - (cf[\damp] * ~vx) + ~ex
         + (cf[\kWall] * ((cf[\wallM] - ~px).max(0) - (~px - (~fieldW - cf[\wallM])).max(0)));
    ay = (~p[\pull] * (hy - ~py)) - (cf[\damp] * ~vy) + ~ey
         + (cf[\kWall] * ((cf[\wallM] - ~py).max(0) - (~py - (~fieldD - cf[\wallM])).max(0)));

    // external attraction / repulsion (sensors, events)
    ~attractors.do { |att|
        var dx = (att[0] * ~fieldW) - ~px, dy = (att[1] * ~fieldD) - ~py;
        var r2 = (dx * dx) + (dy * dy) + 0.05;
        ax = ax + (att[2] * dx / r2);
        ay = ay + (att[2] * dy / r2);
    };

    // repulsion between active flies
    na.do { |i|
        ((na - 1) - i).do { |k|
            var j, dx, dy, d2, d, f;
            j = i + 1 + k;
            dx = ~px[i] - ~px[j];
            dy = ~py[i] - ~py[j];
            d2 = (dx * dx) + (dy * dy);
            if(d2 < (sr * sr) and: { d2 > 1e-10 }) {
                d = d2.sqrt;
                f = cf[\sep] * (1 - (d / sr)) / d;
                ax[i] = ax[i] + (dx * f);  ay[i] = ay[i] + (dy * f);
                ax[j] = ax[j] - (dx * f);  ay[j] = ay[j] - (dy * f);
            };
        };
    };

    ~vx = ~vx + (ax * dt);
    ~vy = ~vy + (ay * dt);

    // --- excitable oscillators: u rises and fluctuates; threshold 1 -> saccade ---
    if(~frame % 10 == 0) { ~calcNeff.value };
    drive = ~p[\rate] * (1 - (~p[\coupling] * ~neff)).clip(0.15, 1);   // lowered by self-excitation

    ~rf = (~rf - dt).max(0);
    act = 1 - ~rf.sign;                               // 1 = not refractory
    ~u = (~u + (act * ((drive * dt) + (Array.fill(~nMax, { 0.gauss(1.0) }) * (cf[\noise] * sd))))).max(-0.5);

    fired = List.new;
    na.do { |i| if(~u[i] >= 1) { fired.add(i) } };

    // saccade: sharp turn of the velocity vector (35-140 degrees) + speed burst
    fired.do { |i|
        var th, s0, s1, dth;
        s0 = hypot(~vx[i], ~vy[i]);
        th = atan2(~vy[i], ~vx[i]);
        dth = rrand(0.6, 2.4) * [-1, 1].choose;
        s1 = s0 + (~p[\kick] * (1 - 1.0.rand).log.neg);
        ~vx[i] = s1 * cos(th + dth);
        ~vy[i] = s1 * sin(th + dth);
        ~u[i] = 0.0;
        ~rf[i] = cf[\refractory];
    };

    // pulse coupling: a flier that fired excites its neighbours (weight falls with distance)
    if((~p[\coupling] > 0) and: { fired.notEmpty }) {
        kk = ~p[\coupling];
        rg = 2 * cf[\range] * cf[\range];
        fired.do { |i|
            na.do { |j|
                var dx, dy;
                if((j != i) and: { ~rf[j] <= 0 }) {
                    dx = ~px[i] - ~px[j];
                    dy = ~py[i] - ~py[j];
                    ~u[j] = ~u[j] + (kk * exp(((dx * dx) + (dy * dy)).neg / rg));
                };
            };
        };
    };

    // cascade statistics
    ~fh[~fi] = fired.size;
    ~fi = (~fi + 1) % 10;
    ~casc = ~fh.sum;
    ~cascMax = max(~casc, ~cascMax - (dt * 0.5));
    ~fireRate = ~fireRate + (((fired.size / (na * dt)) - ~fireRate) * (dt / 20));

    // positions
    ~px = (~px + (~vx * dt)).clip(0, ~fieldW);
    ~py = (~py + (~vy * dt)).clip(0, ~fieldD);
    ~speed = ~vx.hypot(~vy);

    // guard against NaN / blow-up
    chk = ~px.sum + ~py.sum + ~vx.sum + ~vy.sum;
    if(chk.isNaN or: { chk.abs > 1e6 }) {
        ~resetState.(0.1);
        ~nanCount = ~nanCount + 1;
    };

    // movement statistics
    xs = ~px.keep(na);
    ys = ~py.keep(na);
    ~cx = xs.mean;
    ~cy = ys.mean;
    ~rms = (((xs - ~cx).squared + (ys - ~cy).squared).mean).sqrt;
    ~vmean = ~vmean + ((~speed.keep(na).mean - ~vmean) * (dt / 1.5));
    ~vmax = max(~speed.keep(na).maxItem, ~vmax - (dt * 0.05));
    ~flash = (~flash - (dt * 3)).max(0);

    ~analyze.(dt);
};

// ------------------------------------------------------------------
// OSC to Max: /fly ID X Y, normalised 0..1, 100 Hz, active flies only
// Y is flipped (1 - y) to match the Max patch.
// Messages are sent in bundles of 25 to stay below the network MTU.
// ------------------------------------------------------------------
~sendOSC = {
    var msgs = ~nActive.collect { |i| ["/fly", i + 1, ~px[i] / ~fieldW, 1 - (~py[i] / ~fieldD)] };
    msgs.clump(25).do { |chunk| ~maxAddr.sendBundle(nil, *chunk) };
};

// ------------------------------------------------------------------
// Optional OSC input: control the macros from a phone, sensors, other patches
//   /swarm/spread f   /swarm/energy f   /swarm/nervousness f   (0..1)
//   /swarm/scare
// ------------------------------------------------------------------
OSCdef(\swarmSpread, { |msg| ~setMacro.(\spread, msg[1]) }, '/swarm/spread');
OSCdef(\swarmEnergy, { |msg| ~setMacro.(\energy, msg[1]) }, '/swarm/energy');
OSCdef(\swarmNervous, { |msg| ~setMacro.(\nervous, msg[1]) }, '/swarm/nervousness');
OSCdef(\swarmScare, { |msg| ~scare.value }, '/swarm/scare');

// ------------------------------------------------------------------
// Test sound
// ------------------------------------------------------------------
// speed -> loudness curve (approximately as described for the Max patch)
~dbCurve = Env(
    [-38, -34.66, -23.97, -13.9, -10.96, -9.29, -7.4, 3],
    [0.31, 0.31, 0.41, 0.41, 0.89, 4.21, 3.46], \lin);
~gainOf = { |v| ~dbCurve.at(v.clip(0, 10)).dbamp };

~f0 = Array.fill(~nMax, { rrand(160, 220) });

~soundOn = {
    if(s.serverRunning and: { ~grp.isNil }) {
        s.bind {
            ~grp = Group.new(s);
            ~synths = ~nMax.collect { |i|
                Synth(\flyTest2, [\f0, ~f0[i], \amp, 0], ~grp)
            };
            ~lim = Synth.after(~grp, \flyLimit);
        };
    };
};
~soundOff = {
    var g = ~grp, l = ~lim;
    ~synths = nil; ~grp = nil; ~lim = nil;
    // free later, so that messages already in flight still find their group
    SystemClock.sched(s.latency + 0.4, {
        if(g.notNil) { g.free };
        if(l.notNil) { l.free };
        nil
    });
};
~resetAudio = {
    ~soundOff.value;
    ~soundOn.value;
};
~updateSound = {
    s.bind {
        ~nMax.do { |i|
            if(i < ~nActive) {
                ~synths[i].set(
                    \pan, ((~px[i] / ~fieldW) * 2) - 1,
                    \speed, ~speed[i],
                    \amp, ~gainOf.(~speed[i]) * ~cfg[\level]
                );
            } {
                ~synths[i].set(\amp, 0);
            };
        };
    };
};

// Cmd+. frees all server nodes and clears the clocks: reset state and restart the loop
if(~cmdFunc.notNil) { CmdPeriod.remove(~cmdFunc) };
~cmdFunc = {
    ~grp = nil; ~synths = nil; ~lim = nil;
    { if(~soundBtn.notNil and: { ~soundBtn.isClosed.not }) { ~soundBtn.value = 0 } }.defer(0.1);
    AppClock.sched(0.3, { ~start.value; nil });
};
CmdPeriod.add(~cmdFunc);

// ------------------------------------------------------------------
// Main loop, 100 Hz
// ------------------------------------------------------------------
~start = {
    ~task.stop;
    ~task = Task({
        loop {
            try({
                ~step.(~dt);
                ~frame = ~frame + 1;
                if((~frame % 4 == 0) and: { ~synths.notNil }) { ~updateSound.value };
                if(~oscOn) { ~sendOSC.value };
            }, { |err|
                ~errCount = ~errCount + 1;
                if(~errCount % 100 == 1) { err.reportError };
            });
            ~dt.wait;
        };
    }, SystemClock).play;
};
~stop = { ~task.stop };

~start.value;
)


// ------------------------------------------------------------------
// BLOCK 3: window
//   scale: 300 pixels per metre (the 1.4 x 2.0 m field in true proportions)
//   reddish ring around a fly = its excitation u (brighter = closer to a saccade)
//   expanding blue ring = Max would see a manoeuvre here (M > 0.9)
//   tail = where the fly was 0.2 s ago
// ------------------------------------------------------------------
(
var presetNames = [\normal, \calm, \dense, \scattered, \panic];

if(~win.notNil) { ~win.close };
~win = Window("fly swarm - simple v5", Rect(60, 30, 870, 620)).front;

~view = UserView(~win, Rect(10, 10, 420, 600));
~view.animate_(true).frameRate_(30);
~view.drawFunc = { |v|
    var w = v.bounds.width, h = v.bounds.height;
    var sx = w / ~fieldW, sy = h / ~fieldD;

    Pen.color = Color.black;
    Pen.fillRect(Rect(0, 0, w, h));

    // home point
    Pen.color = Color.gray(0.45);
    Pen.width = 1;
    Pen.strokeOval(Rect((~home[0] * sx) - 8, h - (~home[1] * sy) - 8, 16, 16));

    ~nActive.do { |i|
        var px = ~px[i] * sx, py = h - (~py[i] * sy);
        var sp = (~speed[i] / 0.8).clip(0, 1);
        var fl = ~flash[i], r = 5 + (20 * (1 - fl));
        var c = Color.hsv(0.15 - (sp * 0.15), 0.8, 1);
        // excitation
        Pen.color = Color(1, 0.35, 0.35, ~u[i].clip(0, 1) * 0.7);
        Pen.width = 1;
        Pen.strokeOval(Rect(px - 7, py - 7, 14, 14));
        // manoeuvre as seen by Max
        if(fl > 0.01) {
            Pen.color = Color(0.6, 0.9, 1, fl);
            Pen.width = 1.5;
            Pen.strokeOval(Rect(px - r, py - r, r * 2, r * 2));
        };
        Pen.color = c;
        Pen.width = 1;
        Pen.moveTo(Point(px, py));
        Pen.lineTo(Point(px - (~vx[i] * sx * 0.2), py + (~vy[i] * sy * 0.2)));
        Pen.stroke;
        Pen.fillOval(Rect(px - 3, py - 3, 6, 6));
    };

    Pen.stringAtPoint(
        "flies " ++ ~nActive ++ "   mean v " ++ ~vmean.round(0.001) ++ " m/s (Max typical 0.22)   vmax " ++ ~vmax.round(0.01),
        Point(6, 5), Font.default, Color.white);
    Pen.stringAtPoint(
        "manoeuvres " ++ ~crossRate.round(0.01) ++ " /fly/s = 1 per " ++ (1 / ~crossRate.max(0.001)).round(0.1) ++ " s  (Max typical 1 per 2.8 s)",
        Point(6, 19), Font.default, Color.white);
    Pen.stringAtPoint(
        "cascade " ++ ~casc ++ " / max " ++ ~cascMax.round(1) ++ " per 0.1 s   errs " ++ ~errCount
        ++ "   synths " ++ (s.numSynths ? 0) ++ "   cpu " ++ (s.avgCPU ? 0).round(0.1) ++ "%",
        Point(6, 33), Font.default, Color.gray(0.7));
};

// presets (only set the three macros) + scare
presetNames.do { |name, i|
    Button(~win, Rect(440 + ((i % 2) * 210), 10 + ((i div: 2) * 28), 200, 24))
        .states_([[name.asString]])
        .action_({ ~preset.(name) });
};
Button(~win, Rect(650, 66, 200, 24))
    .states_([["SCARE", Color.white, Color.red(0.7)]])
    .action_({ ~scare.value });

// macros
~sl = ();
~sl[\spread] = EZSlider(~win, Rect(440, 104, 410, 26), "spread",
    ControlSpec(0, 1, \lin), { |ez| ~setMacro.(\spread, ez.value, false) }, ~macro[\spread],
    labelWidth: 90, numberWidth: 45);
~sl[\energy] = EZSlider(~win, Rect(440, 134, 410, 26), "energy",
    ControlSpec(0, 1, \lin), { |ez| ~setMacro.(\energy, ez.value, false) }, ~macro[\energy],
    labelWidth: 90, numberWidth: 45);
~sl[\nervous] = EZSlider(~win, Rect(440, 164, 410, 26), "nervousness",
    ControlSpec(0, 1, \lin), { |ez| ~setMacro.(\nervous, ez.value, false) }, ~macro[\nervous],
    labelWidth: 90, numberWidth: 45);
~syncSliders = {
    ~sl[\spread].value = ~macro[\spread];
    ~sl[\energy].value = ~macro[\energy];
    ~sl[\nervous].value = ~macro[\nervous];
};

// number of flies and path through the room
EZSlider(~win, Rect(440, 204, 410, 26), "flies",
    ControlSpec(1, 50, \lin, 1), { |ez| ~setN.(ez.value) }, ~nActive,
    labelWidth: 90, numberWidth: 45);
EZSlider(~win, Rect(440, 234, 410, 26), "homeAmp",
    ControlSpec(0, 0.5, \lin), { |ez| ~tgt[\homeAmp] = ez.value }, ~tgt[\homeAmp],
    labelWidth: 90, numberWidth: 45);
EZSlider(~win, Rect(440, 264, 410, 26), "homePeriod",
    ControlSpec(5, 60, \exp), { |ez| ~tgt[\homePeriod] = ez.value }, ~tgt[\homePeriod],
    labelWidth: 90, numberWidth: 45);

// OSC and test sound
Button(~win, Rect(440, 306, 200, 28))
    .states_([["OSC OFF"], ["OSC ON", Color.black, Color.green]])
    .action_({ |b| ~oscOn = (b.value == 1) });
~soundBtn = Button(~win, Rect(650, 306, 200, 28))
    .states_([["sound OFF"], ["sound ON", Color.black, Color.green]])
    .action_({ |b| if(b.value == 1) { ~soundOn.value } { ~soundOff.value } });
Button(~win, Rect(650, 340, 200, 24))
    .states_([["reset audio"]])
    .action_({
        ~resetAudio.value;
        if(~soundBtn.value == 0) { ~soundBtn.value = 1 };
    });

StaticText(~win, Rect(440, 380, 410, 220)).string_(
    "spread: tight cloud <-> scattered cloud\n"
    ++ "energy: calm <-> excited (speed, manoeuvre rate, burst strength)\n"
    ++ "nervousness: independent flies <-> manoeuvres spread as cascades\n"
    ++ "SCARE: one-off shock that excites all flies at once\n"
    ++ "homeAmp / homePeriod: size and period of the swarm's path through the room\n\n"
    ++ "Max reference (existing recordings): field 1.40 x 2.00 m, 100 Hz,\n"
    ++ "mean speed 0.22 m/s, one manoeuvre (M > 0.9) per fly every ~2.8 s.\n"
    ++ "At energy 0.5 the patch should show roughly these values.\n\n"
    ++ "OSC in:  /swarm/spread  /swarm/energy  /swarm/nervousness  (0..1),  /swarm/scare"
);

~win.onClose = { ~soundOff.value };
)


// ------------------------------------------------------------------
// Useful from code
// ------------------------------------------------------------------
// ~preset.(\panic);   ~scare.value;   ~setN.(20);
// ~setMacros.(0.3, 0.7, 0.4);                      // spread, energy, nervousness at once
// ~cfg[\scareAmt] = 1.0;                           // stronger scare
// ~cfg[\jitterMs] = 1;                             // sensitivity to uneven packet timing in Max
// ~attractors.add([0.8, 0.3, 0.2]);                // a person attracts (x, y normalised; strength 0.1..1)
// ~attractors.clear;
// ~maxAddr = NetAddr("192.168.x.x", 9000);  ~oscOn = true;
// ~stop.value;  ~start.value;
