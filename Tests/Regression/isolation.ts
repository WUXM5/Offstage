/**
 * Disposable VirtualMac only. The "escape" cases intentionally show a
 * document and a floating panel on the guest's main display.
 */
import assert from "node:assert/strict";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { existsSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pending, start, type Probe } from "./probe.ts";
import { verifySeat, type Seat } from "./evidence.ts";

assert(process.platform === "darwin" && execFileSync("/usr/sbin/sysctl", ["-n", "hw.model"], {
	encoding: "utf8",
}).startsWith("VirtualMac"), "Requires a disposable Apple macOS VM");
const bin = resolve(process.argv[2] ?? ".");
const tool = join(bin, "DesktopProbe");
const cli = join(bin, "offstage");
const socket = join(homedir(), "Library/Application Support/Offstage/offstage.sock");
assert(!existsSync(socket) && existsSync(tool) && existsSync(cli));
const area = { width: 1920, height: 1080 };
type Rect = typeof area & { x: number; y: number };
type Surface = { target: string; window: number; frame: Rect; pid: number };
type Reply = {
	ok: boolean; session: string; generation: number; code?: string; display: number; state: string; reason?: string;
	windows: Surface[]; waitingWindows: { window: number; requiresRebind: boolean }[]; windowState: string;
	workspace: { bounds: Rect; area: Rect; workArea: Rect; scale: number; insets: { top: number; bottom: number } };
	area: Rect; idle: string; idleRemaining: number | null; ttl: number; removalDeferred: boolean;
	attachment: { stage: string; waitedMs: number; attempts: number }; incident: { helper: boolean; physical: boolean; pid: number; type: string };
	focusGuard: string; returnedWindows?: { window: number; elapsedMs: number; from: Rect }[];
	parked: string[];
	displays: { screen: string; kind: string; state: string; width: number; height: number; createdBy?: string; task?: string; removedIn?: number; open?: object }[];
	receipt: { id: string }; transition: { movedWindows: number; physicalLayoutChanged: boolean; topologyChanged: boolean };
	capture: string; pixelWidth: number; closed: boolean; reusable: boolean; adapter: string; supported: boolean;
	task: string; pixels: number; sessions: unknown[]; reservations: unknown[]; pending: unknown[]; interruptions: number; targetCount: number;
};

function rpc(op: string, session?: string, args: object = {}, error?: string) {
	assert(existsSync(socket));
	const result = spawnSync(cli, ["desktop", "rpc"], {
		input: JSON.stringify({ op, session, args }), encoding: "utf8", maxBuffer: 16 << 20, timeout: 30_000,
	});
	assert(!result.error && result.stdout, op + " failed " + (result.error || result.stderr));
	const data: Reply = JSON.parse(result.stdout);
	assert(!("credential" in data || "secret" in data));
	assert.equal(data.code, error, JSON.stringify({ op, code: data.code, reason: data.reason,
		incident: data.incident, stage: data.attachment, windows: data.windows?.length }));
	assert.equal(data.ok, !error);
	assert.equal(result.status, error ? 1 : 0);
	return data;
}

function log(label: string, data: object) { console.log(JSON.stringify({ label, ...data })); }
async function until(id: string, ready: (s: Reply) => boolean, op = "status") {
	for (let i = 0; i < 60; i++) {
		const s = rpc(op, id);
		if (ready(s)) return s;
		await delay(80);
	}
	const s = rpc("status", id);
	throw Error(JSON.stringify({ reason: s.reason, state: s.state, windows: s.windows.length, waiting: s.waitingWindows }));
}
async function makePeer(task: Reply) {
	const peer = await start(tool, "peer", task.display, task.workspace);
	const first = await peer.ask<{ a: { id: number }; active: boolean; activations: number }>("firstDocument");
	assert(!first.active && !first.activations);
	return { peer, pid: peer.pid, window: first.a.id };
}
async function seat() {
	const front = await start(tool, "seat");
	await delay(750);
	await front.ask("begin", { moving: true });
	return front;
}
async function finish(front: Probe) {
	const audit = await front.ask<Seat & { frameFailures: Record<string, number> }>("finish");
	const { sentChars, sentClicks, sentMoves, frames, changedFrames, samples, frontChanges, maxGapMs,
		keyLosses, maxFrameGapMs, actualChars, cursorJumps, clipboardDelta, foreignEvents } = audit;
	log("foreground", { sentChars, sentClicks, sentMoves, frames, changedFrames, samples, frontChanges, maxGapMs,
		keyLosses, maxFrameGapMs, actualChars, cursorJumps, clipboardDelta, foreignEvents,
		frameErrors: audit.frameErrors, frameFailures: audit.frameFailures, tapDrops: audit.tapDrops,
		foregroundGeometryChanges: audit.foregroundGeometryChanges, displayChanges: audit.displayChanges, displaySamples: audit.displaySamples });
	verifySeat(audit, true);
	await front.close();
}

async function lifecycle() {
	const batch = rpc("reserve", undefined, { task: "lifecycle", executable: tool, ...area, idle: "always", ttl: 45 });
	const id = batch.session, w = batch.workspace;
	assert.equal(batch.idleRemaining, null);
	assert.equal(w.scale, 2);
	assert.deepEqual(w.area, batch.area);
	// Maximized, a window is as large as the area.
	assert.deepEqual([w.workArea.width, w.workArea.height], [area.width, area.height]);
	assert.equal(w.workArea.height, w.bounds.height - w.insets.top - w.insets.bottom);
	assert.equal(w.area.y, w.bounds.y + w.insets.top);
	log("workspace", { workspace: w, transition: batch.transition });
	for (const [idle, seconds] of [["30m", 1800], ["2h", 7200]] as const) {
		const current = rpc("keep-alive", id, { idle });
		assert(Math.abs(current.idleRemaining! - seconds) < 2);
	}
	rpc("keep-alive", id, { idle: "always" });
	const front = await seat();
	for (const follow of [false, true]) {
		const task = rpc("acquire", id, { task: "round", executable: tool, follow });
		const child = task.session;
		assert.equal(task.ttl, 45);
		assert.equal(task.display, batch.display);
		rpc("keep-alive", id, {}, "OCCUPIED");
		const { peer, pid, window } = await makePeer(task);
		try {
			const refused = rpc("attach", child, { pid: front.pid, window }, "INSTANCE_MISMATCH");
			assert(["preexisting", "birth"].includes(refused.attachment.stage));
			await peer.ask("delayed");
			await delay(150);
			const early = rpc("attach", child, { pid, window, wait: 0 }, "INSTANCE_NOT_READY");
			// AX can disappear before WindowServer finishes its fade-out.
			assert(["accessibility", "windowVisible"].includes(early.attachment.stage));
			const live = rpc("attach", child, { pid, window, wait: 3000 });
			assert.equal(live.attachment.stage, "ready");
			assert(live.attachment.attempts > 1);
			const original = live.windows[0].target;
			// A busy app refuses input, but keeps its task.
			process.kill(pid, "SIGSTOP");
			await delay(5000);
			assert.equal(rpc("status", child).state, "running");
			rpc("click", child, { target: original, x: 5, y: 5 }, "APP_BUSY");
			assert.equal(rpc("status", child).state, "running");
			process.kill(pid, "SIGCONT");
			await delay(500);
			const image = rpc("capture", child, { target: original });
			rpc("subscribe", child, { target: original });
			await peer.ask("hide");
			const waiting = await until(child, s => s.windowState === "waitingForWindow", "windows");
			assert.equal(waiting.waitingWindows[0].window, window);
			assert.equal(waiting.windows.length, 0);
			rpc("key", child, { target: original, code: 0 }, "WINDOW_UNAVAILABLE");
			rpc("frame", child, { target: original }, "WINDOW_UNAVAILABLE");
			await peer.ask("show");
			let back = await until(child, s => s.windows.length === 1 || s.waitingWindows[0]?.requiresRebind, "windows");
			if (!back.windows.length) back = rpc("rebind", child, { window });
			let second = back.windows[0].target;
			assert.notEqual(original, second);
			rpc("click", child, { target: second, capture: image.capture, x: 5, y: 5 }, "STALE_CAPTURE");
			rpc("capture", child, { target: original }, "WINDOW_UNAVAILABLE");

			const external = rpc("begin-action", child, { target: second });
			await peer.ask("hideApp");
			await until(child, s => s.windowState === "waitingForWindow");
			await peer.ask("showApp");
			await delay(400);
			const restored = rpc("end-action", child, { id: external.receipt.id });
			const rechecked = restored.windows.length ? restored : rpc("rebind", child, { window });
			assert.equal(rechecked.interruptions, 0);
			assert.notEqual(rechecked.windows[0].target, second);
			second = rechecked.windows[0].target;

			const action = rpc("begin-action", child, { target: second, mayHide: true });
			await peer.ask("hide");
			await delay(150);
			const ended = rpc("end-action", child, { id: action.receipt.id });
			assert.equal(ended.windowState, "waitingForWindow");
			await peer.ask("show");
			let shown = await until(child, s => s.windows.length === 1 || s.waitingWindows[0]?.requiresRebind, "windows");
			if (!shown.windows.length) shown = rpc("rebind", child, { window });
			assert.equal(shown.interruptions, 0);
			const current = shown.windows[0].target;
			assert.notEqual(current, second);
			rpc("suspend-window", child, { target: current });
			await peer.ask("hide");
			const next = await peer.ask<{ id: number }>(follow ? "show" : "replace");
			await delay(450);
			assert.equal(rpc("windows", child).windows.length, 0);
			if (!follow) {
				assert.notEqual(next.id, window);
				rpc("rebind", child, { window: next.id }, "WINDOW_UNAVAILABLE");
			}
			const fresh = rpc("rebind", child, { previous: window, window: next.id });
			assert.equal(fresh.windows[0].window, next.id);
			assert.notEqual(fresh.windows[0].target, current);

			const sibling = await peer.ask<{ id: number }>("sibling");
			await delay(500);
			const active = await until(child, s => s.windows.length === (follow ? 2 : 1), "windows");
			assert.equal(active.interruptions, 0);
			assert.equal(active.windows.some(row => row.window === sibling.id), follow);
			if (follow) {
				const b = active.windows.find(row => row.window === sibling.id)!;
				assert.equal(rpc("capture", child, { target: b.target }).pixelWidth, 1280);
				rpc("click", child, { target: b.target, x: b.frame.x + 75, y: b.frame.y + 125 });
				await delay(250);
				const docs = await peer.ask<{ b: { downs: number }; a: { downs: number }; activations: number }>("documents");
				// The click also makes the app active. The other document must not notice it.
				assert(docs.activations > 0);
				assert.deepEqual([docs.a.downs, docs.b.downs], [0, 1]);
			}
			assert.equal(rpc("prepare-exit", child).interruptions, 0);
			log("lifecycle", { follow, windows: active.windows.length, stage: live.attachment, display: task.display });
		} finally { await peer.close(); }
		assert(rpc("close", child).reusable);
	}
	await finish(front);
	const closed = rpc("close", id);
	assert(closed.closed && !closed.transition.physicalLayoutChanged);
	log("release", { transition: closed.transition });
}

const within = (a: Rect, b: Rect) => a.x >= b.x && a.y >= b.y && a.x + a.width <= b.x + b.width && a.y + a.height <= b.y + b.height;

/** New windows of the task's app open on the main display and are moved to the task's. */
async function gather() {
	for (const follow of [true, false]) {
		const task = rpc("open", undefined, { task: "gather", executable: tool, follow, ...area });
		const { peer, pid, window } = await makePeer(task);
		const id = task.session;
		try {
			rpc("attach", id, { pid, window });
			const front = await seat();
			const before = Date.now();
			const extra = await peer.ask<{ id: number }>("outside");
			const listed = rpc("windows", id);
			assert.equal(listed.state, "running", listed.reason);
			let s = await until(id, s => s.windows.length === (follow ? 2 : 1), "windows");
			assert.equal(s.interruptions, 0);
			const docs = await peer.ask<{ b: Rect }>("documents");
			assert(within(docs.b, task.workspace.area), JSON.stringify(docs.b));
			if (follow) {
				const b = s.windows.find(w => w.window === extra.id)!;
				rpc("click", id, { target: b.target, x: b.frame.x + 75, y: b.frame.y + 125 });
				await delay(250);
				assert.equal((await peer.ask<{ b: { downs: number } }>("documents")).b.downs, 1);
			}
			const helper = await peer.ask<{ pid: number }>("outsideHelper");
			await delay(2600);
			s = rpc("status", id);
			assert.equal(s.state, "running", s.reason);
			assert.equal(s.interruptions, 0);
			await delay(1500);
			await finish(front);
			log("gathered", { follow, helper: helper.pid, ms: Date.now() - before, returned: s.returnedWindows });
		} finally { await peer.close(); }
		assert(rpc("close", id).closed);
	}

	// Before attach only the program is known.
	const task = rpc("open", undefined, { task: "early", executable: tool, follow: true, ...area });
	const { peer, pid, window } = await makePeer(task);
	try {
		const extra = await peer.ask<{ id: number }>("outside");
		await delay(900);
		const docs = await peer.ask<{ b: Rect }>("documents");
		assert(within(docs.b, task.workspace.area), JSON.stringify(docs.b));
		rpc("attach", task.session, { pid, window });
		const s = await until(task.session, s => s.windows.length === 2, "windows");
		assert(s.windows.some(w => w.window === extra.id));
		assert.equal(s.interruptions, 0);
		log("early", { returned: s.returnedWindows });
	} finally { await peer.close(); }
	assert(rpc("close", task.session).closed);
}

/** Displays connect and disconnect while a task keeps working. */
async function displays(service: Probe) {
	const front = await start(tool, "seat");
	const task = rpc("open", undefined, { task: "steady", executable: tool, ...area });
	const { peer, pid, window } = await makePeer(task);
	const id = task.session;
	let clicks = 0, slowest = 0;
	const probe = async (label: string, change: () => unknown) => {
		let busy = true;
		const work = (async () => { try { return await change(); } finally { busy = false; } })();
		for (let i = 0; busy || i < 4; i++) {
			const timed = (...args: Parameters<typeof rpc>) => {
				const at = Date.now(), reply = rpc(...args);
				slowest = Math.max(slowest, Date.now() - at);
				return reply;
			};
			const now = timed("windows", id);
			timed("click", id, { target: now.windows[0].target, x: now.windows[0].frame.x + 105, y: now.windows[0].frame.y + 128 });
			clicks++;
			await delay(90);
		}
		const result = await work;
		// A slow app can be moved more than a second after the display change.
		await delay(1800);
		const s = rpc("status", id);
		assert.equal(s.state, "running", label + ": " + s.reason);
		assert.equal(s.interruptions, 0, label);
		const doc = await peer.ask<{ a: Rect & { downs: number } }>("firstDocument");
		assert(within(doc.a, s.workspace.area), label + JSON.stringify(doc.a));
		assert.equal(doc.a.downs, clicks, label);
		log("steady", { label, clicks, slowest, generation: s.generation, returned: s.returnedWindows });
		return result;
	};
	const later = (op: string, args: object) => new Promise<Reply>((done, fail) => {
		const child = spawn(cli, ["desktop", "rpc"], { stdio: ["pipe", "pipe", "inherit"] });
		let out = "";
		child.stdout.on("data", d => out += d);
		child.on("close", () => { const r: Reply = JSON.parse(out); r.ok ? done(r) : fail(Error(op + " " + r.code)); });
		child.stdin.end(JSON.stringify({ op, ...args }));
	});
	try {
		const first = rpc("attach", id, { pid, window });
		assert.equal(first.generation, 1);
		const second = await probe("open", () => later("open", { args: { task: "second", executable: tool, ...area } })) as Reply;
		await probe("standing", () => service.ask("loan"));
		await probe("removeStanding", () => service.ask("removeLoan"));
		slowest = 0;
		const queued = await probe("four at once", () => Promise.all([1, 2, 3, 4].map(n =>
			later("open", { args: { task: "queued " + n, executable: tool, width: 2560, height: 1440 } })))) as Reply[];
		// The task gets a turn between two displays.
		assert(slowest < 5000, "waited " + slowest);
		for (const s of [second, ...queued]) assert(rpc("close", s.session).closed);
		assert.equal(rpc("list").parked.length, 5);
		// A long page action of the peer does not hold up others.
		const target = rpc("windows", id).windows[0].target;
		const action = rpc("begin-action", id, { target });
		const third = rpc("open", undefined, { task: "third", executable: tool, width: 2700, height: 1500 });
		rpc("end-action", id, { id: action.receipt.id });
		assert(rpc("close", third.session).closed);
		assert.equal(rpc("status", id).interruptions, 0);
		// An app that does not answer for a while after a display change.
		await peer.ask("slowDisplays");
		await probe("slow app", () => later("open", { args: { task: "fourth", executable: tool, width: 2800, height: 1500 } }));
		const fourth = rpc("list").sessions.find(s => (s as Reply).task === "fourth") as Reply;
		await probe("slow app, removal", () => service.ask("loan").then(() => service.ask("removeLoan")));
		assert(rpc("close", fourth.session).closed);
	} finally { await peer.close(); }
	assert(rpc("close", id).closed);
	await front.close();
}

/** An empty display waits for the next task, and an app waits for its agent. */
async function spares(service: Probe) {
	const count = () => rpc("list").parked.length;
	const gone = async () => {
		for (let i = 0; i < 100 && rpc("list").pixels; i++) await delay(150);
		assert.equal(rpc("list").pixels, 0);
		assert.equal(count(), 0);
	};
	await service.ask("spareLife", { seconds: 8 });
	const first = rpc("open", undefined, { task: "first", executable: tool, ...area });
	assert.equal(rpc("list").displays[0].state, "busy");
	assert(rpc("close", first.session).transition.topologyChanged === false);
	assert.equal(count(), 1);
	assert(rpc("list").displays[0].removedIn! <= 8);
	// The list says which displays are free and how to take one.
	const standing = await service.ask<{ screen: string }>("loan");
	const listed = rpc("list").displays;
	assert.deepEqual(listed.map(d => [d.kind, d.state, d.createdBy]), [["spare", "free", undefined], ["standing", "free", "user"]]);
	// It has to outlast the display behind it.
	assert.equal(listed[0].removedIn, undefined);
	const again = rpc("open", undefined, { task: "from the list", executable: tool, ...listed[0].open });
	assert.equal(again.display, first.display);
	const loan = rpc("open", undefined, { task: "standing", executable: tool, ...listed[1].open });
	const taken = rpc("list").displays;
	assert.deepEqual(taken.map(d => [d.state, d.task, d.open]), [["busy", "from the list", undefined], ["busy", "standing", undefined]]);
	assert.equal(taken[1].screen, standing.screen);
	assert(rpc("close", loan.session).closed);
	assert.equal(rpc("list").displays[1].state, "free");
	assert(rpc("close", again.session).closed);
	await service.ask("removeLoan");
	log("list", { displays: listed });
	const front = await seat();
	await delay(500);
	// Nothing connects or disconnects, so typing is no reason to wait.
	const batch = rpc("reserve", undefined, { task: "second", executable: tool, ...area, ifIdle: true });
	assert.equal(batch.display, first.display);
	assert.equal(batch.transition.topologyChanged, false);
	assert(rpc("close", batch.session, { ifIdle: true }).closed);
	rpc("reserve", undefined, { task: "other size", executable: tool, width: 2560, height: 1440, ifIdle: true }, "USER_ACTIVE");
	await delay(9000);
	assert.equal(count(), 1, "removed while the user types");
	await finish(front);
	await gone();
	log("spare", { reused: true });

	await service.ask("spareLife", { seconds: 600 });
	const other = rpc("open", undefined, { task: "third", executable: tool, ...area });
	assert(rpc("close", other.session).closed);
	assert.equal(count(), 1);
	await service.ask("spareLife", { seconds: 0 });
	await gone();
	log("setting", { released: true });

	await service.ask("patience", { seconds: 40 });
	const task = rpc("open", undefined, { task: "lost", executable: tool, ttl: 10, ...area });
	const { peer, pid, window } = await makePeer(task);
	const id = task.session;
	rpc("attach", id, { pid, window });
	const lost = async () => {
		for (let i = 0; i < 70 && rpc("status", id).state === "running"; i++) await delay(200);
		const s = rpc("status", id);
		assert.equal(s.reason, "HEARTBEAT_EXPIRED");
		return s;
	};
	await lost();
	// Its windows still belong on the display.
	const extra = await peer.ask<{ id: number }>("outside");
	await delay(1000);
	assert(within((await peer.ask<{ b: Rect }>("documents")).b, task.workspace.area));
	await delay(25_000);
	assert.equal(rpc("status", id).state, "paused");
	const back = rpc("resume", id);
	assert.equal(back.state, "running");
	const at = rpc("windows", id).windows[0];
	assert.notEqual(at.window, extra.id);
	assert.equal(rpc("capture", id, { target: at.target }).pixelWidth, at.frame.width * 2);
	await lost();
	for (let i = 0; i < 220 && rpc("status", id).state === "paused"; i++) await delay(200);
	const end = rpc("status", id);
	assert.equal(end.reason, "STILL_RUNNING");
	await peer.close();
	assert(rpc("close", id).closed);
	log("lost", { resumed: true });
}

/** Twenty displays at once. */
async function many() {
	const limit = 20;
	rpc("open", undefined, { task: "small", executable: tool, width: 320, height: 240 }, "USE_PRESET");
	const open: Reply[] = [];
	try {
		for (let i = 0; i < limit; i++) {
			const at = Date.now();
			try { open.push(rpc("open", undefined, { task: "slot " + (i + 1), executable: tool, ...area })); }
			catch (error) {
				// Where macOS stops keeping up depends on the guest. Offstage refuses before the desktop goes down.
				if (i < 12 || !String(error).includes("DISPLAY_OVERLOAD")) throw error;
				break;
			}
			log("connected", { slot: i + 1, ms: Date.now() - at, bounds: open[i].workspace.bounds });
		}
		const all = open.map(s => rpc("status", s.session));
		for (const s of all) assert.equal(s.state, "running", s.task + " " + s.reason);
		for (const [i, s] of all.entries()) for (const other of all.slice(i + 1)) {
			const a = s.workspace.bounds, b = other.workspace.bounds;
			const w = Math.min(a.x + a.width, b.x + b.width) - Math.max(a.x, b.x);
			const h = Math.min(a.y + a.height, b.y + b.height) - Math.max(a.y, b.y);
			assert(!((w >= 0 && h > 0) || (w > 0 && h >= 0)), "displays share an edge");
		}
		const last = all.at(-1)!;
		const { peer, pid, window } = await makePeer(last);
		try {
			const t = rpc("attach", last.session, { pid, window }).windows[0];
			assert.equal(rpc("capture", last.session, { target: t.target }).pixelWidth, t.frame.width * 2);
			rpc("click", last.session, { target: t.target, x: t.frame.x + 105, y: t.frame.y + 128 });
			await delay(250);
			assert.equal((await peer.ask<{ a: { downs: number } }>("firstDocument")).a.downs, 1);
		} finally { await peer.close(); }
	} finally {
		for (const s of open) rpc("heartbeat", s.session);
		for (const s of open.reverse()) assert(rpc("close", s.session).closed);
	}
	log("many", { displays: open.length });
}

async function escape() {
	const front = await start(tool, "seat");
	for (const mode of ["outsideStubborn"]) {
		const task = rpc("open", undefined, { task: mode, executable: tool, strict: true, ...area });
		const { peer, pid, window } = await makePeer(task);
		const id = task.session;
		try {
			const target = rpc("attach", id, { pid, window }).windows[0].target;
			const active = rpc("begin-action", id, { target });
			const start = Date.now();
			await peer.ask(mode);
			const stopped = await until(id, s => s.state === "paused");
			const detectionMs = Date.now() - start;
			assert.equal(stopped.reason, "WINDOW_ESCAPED");
			assert(stopped.incident.physical);
			assert.equal(stopped.incident.pid, pid);
			rpc("end-action", id, { id: active.receipt.id });
			rpc("key", id, { target, code: 0 }, "CONTROL_REVOKED");
			rpc("resume", id, {}, "WINDOW_ESCAPED");
			assert((await front.ask("state")).active);
			log("blocked", { mode, reason: stopped.reason, detectionMs });
		} finally { await peer.close(); }
		assert(rpc("close", id).closed);
	}
	await front.close();
}

const wardens = () => spawnSync("/usr/bin/pgrep", ["-f", "offstage focus-guard"], { encoding: "utf8" })
	.stdout.split("\n").filter(Boolean).map(Number);

async function openGuarded(name: string) {
	const task = rpc("open", undefined, { task: name, executable: tool, strict: true, ...area });
	assert.equal(task.focusGuard, "active");
	assert.equal(wardens().length, 1);
	const { peer, pid, window } = await makePeer(task);
	rpc("attach", task.session, { pid, window });
	return { id: task.session, peer };
}

async function focus() {
	// The editor uses the peer's binary. Start it first, or it counts as the peer.
	const front = await start(tool, "seat");
	const task = await openGuarded("focus");
	await delay(500);
	await front.ask("begin", { moving: true });
	for (let round = 1; round <= 3; round++) {
		for (const op of ["stealActivation", "stealPanel", "stealMenu"]) {
			await task.peer.ask(op);
			await delay(400);
			const s = rpc("status", task.id);
			assert.equal(s.state, "running", op + " " + s.reason);
			assert.equal(s.interruptions, 0);
			log("refused", { round, op });
		}
	}
	await finish(front);
	await task.peer.close();
	assert(rpc("close", task.id).closed);
	await delay(600);
	// It stays for the next task and lets everyone in.
	const resting = wardens();
	assert.equal(resting.length, 1);
	const anyone = await seat();
	await delay(2600);
	await finish(anyone);
	const next = await openGuarded("again");
	assert.deepEqual(wardens(), resting);
	await next.peer.close();
	assert(rpc("close", next.id).closed);

	// Without the warden the task falls back to detection, and typing survives.
	for (const op of ["stealPanel", "stealMenu"]) {
		const editor = await start(tool, "seat");
		const next = await openGuarded(op);
		for (const pid of wardens()) process.kill(pid, "SIGKILL");
		await delay(500);
		assert.equal(rpc("status", next.id).focusGuard, "unavailable");
		await delay(300);
		await editor.ask("begin", { moving: true });
		await delay(2600);
		await finish(editor);
		await next.peer.ask(op);
		const stopped = await until(next.id, s => s.state === "paused");
		assert.equal(stopped.reason, "ISOLATION_BREACH");
		assert.equal(stopped.incident.type, "keyboard");
		log("detected", { op, incident: stopped.incident.type });
		await next.peer.close();
		assert(rpc("close", next.id).closed);
		await delay(400);
	}
}

/** Neither process may leave the session without a keyboard. */
async function crash(service: Probe) {
	const front = await start(tool, "seat");
	const task = await openGuarded("crash");
	await service.crash();
	// Let the lost display settle before auditing the foreground.
	await delay(3500);
	assert.equal(wardens().length, 0);
	// Its window moved to the main display together with the lost screen.
	await task.peer.close();
	await front.ask("begin", { moving: true });
	await delay(2600);
	await finish(front);
	const later = await seat();
	await delay(2600);
	await finish(later);
	rmSync(socket);
	log("recovered", { wardens: 0 });
}

/** The process that has the displays. */
const holders = () => spawnSync("/usr/bin/pgrep", ["-f", cli + " hold-displays"], { encoding: "utf8" }).stdout.trim().split("\n").filter(Boolean).map(Number);

/** Offstage crashes, or is updated. The next run has the same displays, and the tasks go on. Returns that run. */
async function restart(service: Probe) {
	for (const end of ["crash", "restart"] as const) {
		const task = await openGuarded(end);
		const before = rpc("windows", task.id);
		const command = spawn(cli, ["run", "--task", "command", "--", "/bin/sh", "-c", "for i in $(seq 1 24); do sleep 0.5; done"], { stdio: ["ignore", "inherit", "pipe"] });
		let notes = "";
		command.stderr.on("data", d => notes += d);
		const ended = new Promise(done => command.on("close", done));
		await delay(3000);
		const online = rpc("list").displays.map(d => d.screen);
		assert.equal(online.length, 2);
		const holder = holders();
		assert.equal(holder.length, 1);
		await service.end(end);
		rmSync(socket, { force: true });
		service = await start(tool, "service");
		assert.deepEqual(holders(), holder);
		assert.deepEqual(rpc("list").displays.map(d => d.screen), online);
		const s = rpc("status", task.id);
		assert.deepEqual([s.state, s.reason, s.display, s.area], ["paused", "RESTARTED", before.display, before.area]);
		assert.equal(rpc("resume", task.id).state, "running");
		const after = await until(task.id, s => s.windows?.length === 1);
		assert.deepEqual([after.windows[0].window, after.windows[0].frame], [before.windows[0].window, before.windows[0].frame]);
		// The command never noticed.
		assert.equal(await ended, 0, notes);
		await task.peer.close();
		assert(rpc("close", task.id).closed);
		await delay(1500);
		log("went on", { end });
	}
	return service;
}

/** WindowServer halts all input for 250 ms when the process connecting a display does not answer its notice. */
function unanswered(pid: number) {
	const found = spawnSync("/usr/bin/log", ["show", "--last", "10m", "--style", "compact", "--predicate",
		`process == "WindowServer" AND eventMessage CONTAINS "second wait for reply"`], { encoding: "utf8" });
	assert.equal(found.status, 0);
	const waits = new Map<string, number[]>();
	for (const [, at, owner] of found.stdout.matchAll(/^(\S+ \S+) .*Timed out.*PID (\d+)\)/gm)) waits.set(at, [...waits.get(at) ?? [], Number(owner)]);
	// When everyone misses the deadline, the whole guest stalled. The last few recover within two seconds.
	const stalls = [...waits].filter(([, owners]) => owners.length >= 4).map(([at]) => Date.parse(at));
	return [...waits].filter(([at, owners]) => owners.includes(pid) && owners.length < 4 &&
		!stalls.some(stall => Date.parse(at) >= stall && Date.parse(at) - stall < 2000)).length;
}

async function idle() {
	const active = await seat();
	await delay(2600);
	rpc("reserve", undefined, { task: "busy", executable: tool, ...area, ifIdle: true }, "USER_ACTIVE");
	assert.equal(rpc("list").pixels, 0);
	await finish(active);
	await delay(3400);
	const quiet: Reply = JSON.parse(execFileSync(cli, ["desktop", "reserve", "--task", "quiet",
		"--executable", tool, "--if-idle"], { encoding: "utf8" }));
	assert(quiet.ok && quiet.session);
	const typing = await seat();
	await delay(2600);
	rpc("close", quiet.session, { ifIdle: true }, "USER_ACTIVE");
	assert.equal(rpc("status", quiet.session).state, "idle");
	await finish(typing);
	await delay(3400);
	assert(rpc("close", quiet.session, { ifIdle: true }).closed);
	log("idleOnly", { refusedWhileBusy: 2, changedWhileQuiet: 2 });
	const batch = rpc("reserve", undefined, { task: "expiry", executable: tool, ...area, ttl: 10 });
	const front = await seat();
	await delay(10200);
	assert(rpc("status", batch.session).removalDeferred);
	rpc("acquire", batch.session, { task: "expired", executable: tool }, "RESERVATION_REVOKED");
	await finish(front);
	const grant = join(homedir(), "Library/Application Support/Offstage/Controllers", batch.session + ".json");
	for (let i = 0; i < 60 && (rpc("list").pixels || existsSync(grant)); i++) await delay(150);
	assert.equal(rpc("list").pixels, 0);
	assert(!existsSync(grant));
	log("deferredUntilIdle", { released: true });
}

async function launch(app: string) {
	const path = resolve(app);
	const decision = rpc("preflight", undefined, { app: path });
	if (!decision.supported) {
		rpc("open", undefined, { task: "unsupported", app: path, strict: true, ...area }, "UNSUPPORTED_BACKGROUND");
		rpc("reserve", undefined, { task: "unsupported", app: path, ...area }, "UNSUPPORTED_BACKGROUND");
		assert.equal(rpc("list").pixels, 0);
		log("unsupported", { refused: true });
		return;
	}
	const task = rpc("open", undefined, { task: "launch", app: path, strict: true, follow: true, ...area });
	const id = task.session;
	const front = await seat();
	try {
		const launched = rpc("launch", id);
		assert.equal(launched.windows.length, 1);
		assert.equal(launched.interruptions, 0);
		const first = launched.windows[0];
		assert.equal(rpc("capture", id, { target: first.target }).pixelWidth, first.frame.width * 2);
		if (decision.adapter === "chrome") {
			const next = rpc("new-window", id);
			assert.equal(next.windows.length, 2);
			assert.equal(next.windows[0].target, first.target);
			assert.notEqual(next.windows[1].target, first.target);
			for (const t of next.windows) {
				assert.equal(rpc("capture", id, { target: t.target }).pixelWidth, t.frame.width * 2);
			}
		} else rpc("new-window", id, {}, "INVALID_SCOPE");
		await delay(1600);
		assert.equal(rpc("status", id).interruptions, 0);
		log("launch", { adapter: decision.adapter, windows: rpc("windows", id).windows.length });
		await finish(front);
	} finally { rpc("status", id); assert(rpc("close", id).closed); }
}

async function corner() {
	const driver = join(bin, "Corner");
	assert(existsSync(driver), "Build the guest-only Corner helper first");
	const batch = rpc("reserve", undefined, { task: "corner", executable: tool, ...area, ttl: 180 });
	try {
		const task = rpc("acquire", batch.session, { task: "edge", executable: tool });
		try {
			const result = spawnSync(driver, [String(task.display)], { encoding: "utf8", timeout: 135_000 });
			assert(!result.error && result.stdout, result.stderr || "Guest corner helper failed: " + result.status);
			const audit = JSON.parse(result.stdout);
			log("corner", audit);
			assert.equal(result.status, 0);
			assert.equal(audit.trials, 44);
			assert.equal(audit.rawOutside + audit.deliveredOutside + audit.entered, 0);
			assert(audit.pulls <= 2, "The pointer stays at the corner until the mouse is pulled back");
			const status = rpc("status", task.session);
			assert.equal(status.state, "running");
			assert.equal(status.interruptions, 0);
		} finally { rpc("close", task.session); }
	} finally { assert(rpc("close", batch.session).closed); }
}

// A display in use keeps its coordinates while others come and go, and the
// user's hot corners still work.
async function arrange(service: Probe) {
	const helper = join(bin, "Screens");
	assert(existsSync(helper), "Build the guest-only Screens helper first");
	const large = { width: 1920, height: 1080 };
	// Leave time between changes. Close together, macOS itself keeps the service from answering in time.
	const open = async (task: string, size = area) => {
		const reply = rpc("open", undefined, { task, executable: tool, ...size });
		await delay(2500);
		return reply;
	};
	const watch = async (task: Reply) => {
		const child = spawn(helper, ["watch", String(task.display)], { stdio: ["pipe", "pipe", "inherit"] });
		let out = "";
		await new Promise(ready => child.stdout.on("data", d => { out += d; if (out.length > 1) ready(null); }));
		return () => new Promise<number[][]>(done => { child.on("close", () => done(JSON.parse(out))); child.stdin.end(); });
	};
	const still = async (label: string, task: Reply, places: number[][]) => {
		assert.equal(places.length, 1, label + JSON.stringify(places));
		const s = rpc("status", task.session);
		assert.equal(s.state, "running");
		assert.deepEqual(s.workspace.area, task.area, label);
		log("still", { when: label, at: places[0] });
	};
	const cleared = async () => {
		await delay(2500);
		for (let i = 0; i < 60 && rpc("list").displays.length; i++) await delay(150);
		assert.equal(rpc("list").displays.length, 0);
	};

	await service.ask("spareLife", { seconds: 1 });
	const first = await open("first");
	const firstPlaces = await watch(first);
	// Wider and taller than the primary display, where macOS inserts it on the right.
	const second = await open("second", large);
	await still("another connects", first, await firstPlaces());
	const secondPlaces = await watch(second);
	rpc("close", first.session);
	// Well past the time a free display is kept.
	await delay(5000);
	assert.equal(rpc("list").parked.length, 1);
	await still("the one before it ends", second, await secondPlaces());
	rpc("close", second.session);
	await cleared();
	await service.ask("spareLife", { seconds: 0 });

	// With a window on it too. macOS draws the window's buttons as a window of their own.
	for (const occupied of [false, true]) {
		const own = occupied ? await start(tool, "documents") : undefined;
		const place = async () => {
			const { id, x, y, width, height } = (await own!.ask<{ a: Rect & { id: number } }>("firstDocument")).a;
			return { id, x, y, width, height };
		};
		// While a window animates in, WindowServer reports it smaller than it is.
		if (own) await delay(1500);
		const before = own && await place();
		await service.ask("loan");
		await delay(2500);
		if (before) assert(!(await service.ask<{ refused: boolean }>("tryPlace", { window: before.id })).refused);
		const third = await open("third", large);
		const thirdPlaces = await watch(third);
		await service.ask("removeLoan");
		await delay(2500);
		await still("a standing display before it is removed", third, await thirdPlaces());
		if (before) {
			assert.deepEqual(await place(), before);
			await own!.close();
		}
		rpc("close", third.session);
		await cleared();
	}

	// After an earlier display goes, macOS treats the later ones as unplugged in this process and
	// captures turn black. Free displays leave with it, and one with a task keeps it connected.
	await service.ask("spareLife", { seconds: 60 });
	await service.ask("loan");
	await delay(2500);
	const free = await open("free");
	rpc("close", free.session);
	assert.equal(rpc("list").displays.length, 2);
	await service.ask("removeLoan");
	await cleared();
	const early = await open("early"), late = await open("late", large);
	rpc("close", early.session);
	await service.ask("spareLife", { seconds: 1 });
	await delay(3000);
	const held = rpc("list").displays;
	assert.deepEqual(held.map((d: { state: string }) => d.state), ["free", "busy"]);
	assert.equal(held[0].removedIn, undefined);
	rpc("close", late.session);
	await cleared();
	await service.ask("spareLife", { seconds: 0 });

	// 6 is Disable Screen Saver, which changes nothing here. The Dock logs every trigger.
	const corners = ["br", "bl", "tr", "tl"];
	const triggered = (since: number) => execFileSync("/usr/bin/log", ["show", "--start", "@" + since, "--info", "--style", "compact",
		"--predicate", `process == "Dock" AND eventMessage CONTAINS "handling mouse enter action 6"`], { encoding: "utf8" }).includes(" Dock[");
	const set = (active: string[]) => {
		for (const c of corners) {
			execFileSync("defaults", ["write", "com.apple.dock", `wvous-${c}-corner`, "-int", active.includes(c) ? "6" : "1"]);
			execFileSync("defaults", ["write", "com.apple.dock", `wvous-${c}-modifier`, "-int", "0"]);
		}
		execFileSync("killall", ["Dock"]);
		return delay(4000);
	};
	try {
		for (const active of [["br"], ["br", "bl"]]) {
			await set(active);
			const task = await open("corner"), places = await watch(task);
			// macOS remembers where these two were with the corners set before.
			const behind = await open("behind it");
			await still("connected somewhere else before", task, await places());
			for (const c of active) {
				const since = Math.floor(Date.now() / 1000);
				await delay(1000);
				execFileSync(helper, ["corner", c]);
				const works = triggered(since);
				log("hotCorner", { active, corner: c, works, displays: [task.area, behind.area] });
				assert(works, c);
			}
			rpc("close", behind.session);
			rpc("close", task.session);
			await cleared();
		}
	} finally { await set([]); }
}

// Alternate a cooperating process and a signed system app without detaching
// the display. Every transition still retires the previous grant.
async function mixed() {
	const app = "/System/Applications/Calculator.app";
	const other = "/System/Applications/TextEdit.app";
	const request = ["desktop", "reserve", "--task", "mixed", "--app", app, "--app", other,
		"--executable", tool, "--width", String(area.width), "--height", String(area.height)];
	const batch: Reply = JSON.parse(execFileSync(cli, request, { encoding: "utf8" }));
	const id = batch.session;
	try {
		assert(batch.ok && batch.targetCount === 3);
		rpc("acquire", id, { task: "wrong binary", executable: "/usr/bin/true" }, "INSTANCE_MISMATCH");
		rpc("acquire", id, { task: "wrong mode", executable: app + "/Contents/MacOS/Calculator" }, "INSTANCE_MISMATCH");
		rpc("acquire", id, { task: "ambiguous", executable: tool, app }, "INVALID_SCOPE");
		const front = await seat();
		const seen = new Set<string>();
		for (const scope of [{ executable: tool }, { app }, { executable: tool }, { app: other }]) {
			const s = rpc("acquire", id, { task: "one", ...scope });
			assert(s.display === batch.display && s.windows.length === 0 && !seen.has(s.session));
			seen.add(s.session);
			rpc("acquire", id, { task: "busy", app }, "OCCUPIED");
			if (scope.executable) {
				const { peer, pid, window } = await makePeer(s);
				try {
					const first = rpc("attach", s.session, { pid, window }).windows[0];
					rpc("click", s.session, { target: first.target, x: first.frame.x + 105, y: first.frame.y + 128 });
					const text = "Offstage 幕后 ".repeat(12);
					rpc("text", s.session, { target: first.target, text });
					await delay(200);
					const doc = await peer.ask<{ a: { text: string }; keys: number; keyUps: number }>("firstDocument");
					assert.equal(doc.a.text, text);
					assert.equal(doc.keys, doc.keyUps);
					rpc("prepare-exit", s.session);
				} finally { await peer.close(); }
			} else {
				assert.equal(rpc("launch", s.session).windows.length, 1);
			}
			const closed = rpc("close", s.session);
			assert(closed.closed && closed.reusable);
			rpc("status", s.session, {}, "SESSION_NOT_FOUND");
			assert.equal(rpc("status", id).state, "idle");
		}
		await finish(front);
		log("mixed", { children: seen.size, displays: 1, targets: batch.targetCount });
	} finally {
		assert(rpc("close", id).closed);
	}
}

async function reuse(app: string) {
	const path = resolve(app);
	const reservation = rpc("reserve", undefined, { task: "reuse", app: path, idle: "always", ...area });
	const id = reservation.session;
	rpc("acquire", id, { task: "other scope", executable: tool }, "INVALID_SCOPE");
	const other = path.includes("TextEdit") ? "/System/Applications/Calculator.app" : "/System/Applications/TextEdit.app";
	rpc("acquire", id, { task: "other app", app: other }, "INSTANCE_MISMATCH");
	const browser = reservation.adapter === "chrome";
	const received: string[] = [];
	const web = createServer((req, res) => {
		received.push(req.url!);
		res.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
		res.end("<!doctype html><html><body style='margin:0'><textarea style='width:100vw;height:100vh'></textarea>" +
			"<script>document.addEventListener('click',()=>fetch('/click-'+location.hash.slice(1)));" +
			"document.addEventListener('input',e=>{if(e.target.value==='orchid')fetch('/exact-'+location.hash.slice(1))})</script></body></html>");
	});
	if (browser) await new Promise<void>(resolve => web.listen(0, "127.0.0.1", resolve));
	const pids = new Set<number>();
	try {
		const front = await seat();
		for (let i = 0; i < 3; i++) {
			const task = rpc("acquire", id, { task: "round " + i, app: path, follow: true });
			assert.equal(task.display, reservation.display);
			const child = task.session;
			let passed = false;
			try {
				const address = web.address();
				received.length = 0;
				const args = browser && address && typeof address !== "string"
					? { url: "http://127.0.0.1:" + address.port + "/#left", x: 40, y: 45, width: 860, height: 720 } : {};
				const first = rpc("launch", child, args).windows[0];
				assert(!pids.has(first.pid));
				pids.add(first.pid);
				if (browser) {
					await delay(900);
					assert(received.includes("/"));
					rpc("click", child, { target: first.target, x: first.frame.x + 400, y: first.frame.y + 350 });
					await delay(350);
					assert(received.includes("/click-left"));
					rpc("text", child, { target: first.target, text: "orchid" });
					await delay(500);
					assert(received.includes("/exact-left"));
					const second = rpc("new-window", child, { ...args, x: 980, url: args.url!.replace("#left", "#right") }).windows;
					assert.equal(second.length, 2);
					const right = second.find(t => t.target !== first.target)!;
					assert.equal(right.frame.x, 980);
					await delay(650);
					received.length = 0;
					rpc("click", child, { target: right.target, x: right.frame.x + 300, y: right.frame.y + 315 });
					await delay(400);
					assert(received.includes("/click-right") && !received.includes("/click-left"));
					rpc("text", child, { target: right.target, text: "orchid" });
					await delay(400);
					assert(received.includes("/exact-right") && !received.includes("/exact-left"));
				}
				const active = rpc("windows", child);
				assert.equal(active.interruptions, 0);
				assert.equal(active.windows.length, browser ? 2 : 1);
				for (const t of active.windows) {
					assert.equal(t.pid, first.pid);
					assert.equal(rpc("capture", child, { target: t.target }).pixelWidth, t.frame.width * 2);
				}
				log("reuse", { round: i + 1, display: task.display, windows: active.windows.length, browserInput: browser });
				passed = true;
			} finally {
				const state = rpc("status", child);
				if (!passed) log("incomplete", { round: i + 1, state: state.state, reason: state.reason,
					incident: state.incident, received, interruptions: state.interruptions, windows: state.windows.length });
				const closed = rpc("close", child);
				if (passed) assert(closed.reusable);
			}
			assert.equal(rpc("status", id).state, "idle");
		}
		await finish(front);
	} finally {
		if (browser) web.close();
		const closed = rpc("close", id);
		assert(closed.closed && !closed.transition.physicalLayoutChanged);
		log("transitions", { start: reservation.transition, end: closed.transition });
	}
}

async function shutdownGuard(service: Probe) {
	for (const attach of [false, true]) {
		const late = rpc("open", undefined, { task: "late peer", executable: tool, strict: true, ...area });
		const { peer, pid, window } = await makePeer(late);
		try {
			if (attach) {
				await peer.ask("delayed");
				await delay(200);
				rpc("attach", late.session, { pid, window, wait: 0 }, "INSTANCE_NOT_READY");
				assert.equal(rpc("status", late.session).windows.length, 0);
			}
			const refused = rpc("close", late.session, {}, "CLEANUP_PENDING");
			assert.equal(refused.reason, attach ? "STILL_RUNNING" : "OCCUPIED");
			await delay(1100);
			const doc = await peer.ask<{ a: Rect }>("firstDocument");
			assert.equal(doc.a.x, late.area.x + 48);
			assert.equal(doc.a.y, late.area.y + 60);
			assert.equal(rpc("status", late.session).workspace.area.x, late.area.x);
			log("late", { attach, reason: refused.reason, display: late.display });
		} finally { await peer.close(); }
		assert(rpc("close", late.session).closed);
	}
	const task = rpc("open", undefined, { task: "keep live peer", executable: tool, strict: true, ...area });
	const { peer, pid, window } = await makePeer(task);
	try {
		rpc("attach", task.session, { pid, window });
		const { readyToExit } = await service.ask("tryShutdown");
		assert.equal(readyToExit, false);
		const s = rpc("status", task.session);
		assert.equal(s.state, "attention");
		assert.equal(s.reason, "STILL_RUNNING");
		assert.equal(s.workspace.area.x, task.area.x);
		assert.equal(s.display, task.display);
		log("kept", { reason: s.reason, display: task.display });
	} finally { await peer.close(); }
	assert(rpc("close", task.session).closed);
}

try {
	let service = await start(tool, "service");
	switch (process.argv[3]) {
		case "lifecycle": await lifecycle(); break;
		case "escape": await escape(); break;
		case "gather": await gather(); break;
		case "displays": await displays(service); break;
		case "many": await many(); break;
		case "spares": await spares(service); break;
		case "shutdown": await shutdownGuard(service); break;
		case "focus": await focus(); break;
		case "crash": await crash(service); break;
		case "restart": service = await restart(service); break;
		case "idle": await idle(); break;
		case "mixed": await mixed(); break;
		case "corner": await corner(); break;
		case "arrange": await arrange(service); break;
		case "launch": assert(process.argv[4]); await launch(process.argv[4]); break;
		case "reuse": assert(process.argv[4]); await reuse(process.argv[4]); break;
		default: throw Error("Choose lifecycle, escape, gather, displays, many, spares, focus, crash, restart, idle, shutdown, mixed, corner, arrange, launch APP, or reuse APP");
	}
	if (process.argv[3] !== "crash") {
		const report = rpc("list");
		assert.equal(report.sessions.length + report.reservations.length + report.pixels + rpc("recovery").pending.length, 0);
		const waits = [service.pid, ...holders()].map(unanswered).reduce((a, b) => a + b, 0);
		log("clean", { released: true, unanswered: waits });
		// While displays come and go this fast, a slow guest misses the deadline whatever Offstage does.
		// Four comparisons with older versions found no difference, so `arrange` only reports it.
		// So does `restart`: 0.10.5 also misses it once when two displays go together, without any restart.
		if (!["arrange", "restart"].includes(process.argv[3])) assert.equal(waits, 0);
	}
} finally {
	for (const close of [...pending].reverse()) await close();
}
