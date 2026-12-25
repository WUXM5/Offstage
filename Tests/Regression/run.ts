/**
 * Standalone AppKit integration tests. Run in a disposable Apple macOS VM.
 * The real offstage CLI, control socket and input service are under test.
 */
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { pending, start, type Probe } from "./probe.ts";
import { verifySeat, verifyOverlap, type Seat, type Timeline } from "./evidence.ts";

assert(process.platform === "darwin" &&
	execFileSync("/usr/sbin/sysctl", ["-n", "hw.model"], { encoding: "utf8" }).startsWith("VirtualMac"),
	"This suite generates foreground input. Use a disposable Apple macOS virtual machine.");
const bin = resolve(process.argv[2] ?? ".");
const tool = join(bin, "DesktopProbe");
const cli = resolve(process.argv[4] ?? join(bin, "offstage"));
const dialogs = process.argv[3] === "dialogs";
const preview = process.argv[3] === "preview";
const installed = preview || process.argv[3] === "banners" || process.argv[3] === "quiet";
const banners = process.argv[3] === "banners";

const rounds = installed ? 3 : dialogs ? 1 : Number(process.argv[3] ?? "4");
assert(Number.isInteger(rounds) && rounds >= 1 && rounds <= 10);
assert(existsSync(tool) && existsSync(cli));
const socket = join(homedir(), "Library/Application Support/Offstage/offstage.sock");
assert(installed === existsSync(socket), installed ? "Launch the guest app first" : "An existing desktop service owns the socket");
if (installed) assert.equal(cli, "/Applications/Offstage.app/Contents/Helpers/offstage");

type Rect = { x: number; y: number; width: number; height: number };
type Result = {
	ok: boolean; code: string; session: string; generation: number; state: string; reason?: string; reservation: string;
	area: Rect; display: number; windows: { target: string; window: number; dialog: boolean; frame: Rect }[]; controls: { control: string; role: string }[];
	position: { x: number; y: number } | null; pressed: boolean; keysHeld: number; interruptions: number;
	closed: boolean; reusable: boolean; cursor: boolean; pixelWidth: number; pixelHeight: number; sha256: string;
	sessions: unknown[]; reservations: unknown[]; parked: unknown[]; pixels: number; pending: unknown[];
};
type Document = {
	a: Rect & { id: number; text: string; dragsAt: number[]; lastX: number; lastY: number;
		downs: number; ups: number; scrolls: number; modified: number };
	unchanged: boolean; active: boolean; activations: number; keysAt: number[]; keys: number; keyUps: number; modifiedKeys: number;
};
function rpc(op: string, session?: string, args: object = {}, expected?: string): Result {
	assert(existsSync(socket), "Test service exited");
	const reply = spawnSync(cli, ["desktop", "rpc"], {
		input: JSON.stringify({ op, session, args }), encoding: "utf8", timeout: 40_000, maxBuffer: 16 * 1024 * 1024,
	});
	assert(!reply.error && reply.stdout, op + ": " + (reply.error || reply.stderr));
	const row = JSON.parse(reply.stdout) as Result;
	assert(!("credential" in row || "secret" in row));
	assert.equal(row.ok, !expected, op + " " + (row.code || "unexpected success"));
	assert.equal(reply.status, expected ? 1 : 0);
	if (expected) assert.equal(row.code, expected, op);
	return row;
}
const log = (label: string, data: object) => console.log(JSON.stringify({ label, ...data }));
const document = (peer: Probe) => peer.ask<Document>("firstDocument");
const sessions = new Set<string>();
// The installed app survives assertion failures. Release only this run's grants.
const owned = new Set<string>();
const processes = new Set<number>();
const refs = new Set<string>();
const timings: number[][] = [];
const drags: number[][] = [];
const area = { width: 1920, height: 1080 };

async function runCase(seat: Probe, batch: Result, round: number, scenario: "editor" | "layout") {
	const args = { executable: tool, task: scenario + "-" + round };
	const child = rpc("acquire", batch.session, args);
	const id = child.session;
	owned.add(id);
	assert.equal(child.reservation, batch.session);
	assert.notEqual(id, batch.session);
	assert(!sessions.has(id));
	sessions.add(id);
	assert.equal(child.display, batch.display);
	assert.deepEqual(child.area, batch.area);
	assert(!child.position && !child.keysHeld && !child.pressed && !child.windows.length);
	rpc("acquire", batch.session, args, "OCCUPIED");
	rpc("close", batch.session, {}, "OCCUPIED");
	const peer = await start(tool, "peer", child.display);
	try {
		assert(!processes.has(peer.pid));
		processes.add(peer.pid);
		const initial = await document(peer);
		assert(initial.unchanged && !initial.active && initial.activations === 0);
		assert.equal(initial.a.text, "");
		if (installed) await seat.ask("hold");
		const attached = rpc("attach", id, { pid: peer.pid, window: initial.a.id });
		if (installed) {
			await delay(350);
			await seat.ask("release");
			rpc("progress", id, { completed: 3, total: 2 }, "INVALID_ARGUMENT");
			const row = rpc("progress", id, { completed: 1, total: 3 }) as Result & { progress: object };
			assert.deepEqual(row.progress, { completed: 1, total: 3 });
		}
		assert.equal(attached.windows.length, 1);
		const { target, frame } = attached.windows[0];
		assert(!refs.has(target));
		refs.add(target);
		assert.equal(initial.a.x - child.area.x, frame.x);
		assert.equal(initial.a.y - child.area.y, frame.y);
		assert.equal(frame.width, 700);
		assert.equal(initial.a.height, frame.height);
		assert(frame.x >= 0 && frame.y >= 0 && frame.x + frame.width <= area.width && frame.y + frame.height <= area.height);
		const screenshot = rpc("capture", id, { target });
		assert.equal(screenshot.cursor, false);
		assert.equal(screenshot.pixelWidth, 2 * frame.width);
		assert.equal(screenshot.pixelHeight, 2 * frame.height);
		const point = { target, x: frame.x + 105, y: frame.y + 128 };
		if (scenario === "editor") {
			rpc("click", id, { target }, "NOT_POSITIONED");
			rpc("move", id, point);
			rpc("click", id, { target });
			rpc("scroll", id, { target, dx: 0, dy: -100 });
			for (let i = 0; i < 16; i++) {
				rpc("key", id, { target, code: 0 });
				await delay(90);
			}
			rpc("text", id, { target, text: "Offstage 幕后" });
		} else {
			await seat.ask("hold");
			try {
				rpc("drag", id, { ...point, toX: point.x + 166, toY: point.y + 36, steps: 32 });
			} finally { await seat.ask("release"); }
			for (const [action, width] of [["narrow", 440], ["restoreWidth", 700]] as const) {
				const ticket = rpc("begin-action", id, { target }) as Result & { request: string };
				const resized = await peer.ask<Rect>(action);
				assert.equal(resized.width, width);
				await delay(125);
				const after = rpc("end-action", id, { id: ticket.request, failed: false });
				assert.equal(after.state, "running");
				assert.equal(after.windows[0].frame.width, width);
				assert.equal(after.position, null);
				assert.equal(rpc("capture", id, { target }).pixelWidth, width * 2);
			}
		}
		await delay(150);
		const done = await document(peer);
		// The first input made it active, without taking the front.
		assert(done.active && done.activations === 1 && done.unchanged);
		assert.equal(done.a.modified + done.modifiedKeys, 0);
		assert.equal(done.keys, done.keyUps);
		assert.equal(done.a.downs, 1);
		assert.equal(done.a.ups, 1);
		if (scenario === "editor") {
			assert.equal(done.a.text, "a".repeat(16) + "Offstage 幕后");
			assert(done.a.scrolls > 0);
			assert.notEqual(rpc("capture", id, { target }).sha256, screenshot.sha256);
			timings.push(done.keysAt);
		} else {
			assert.equal(done.a.text, "");
			assert(done.a.dragsAt.length > 0);
			assert(Math.abs(done.a.lastX - 271) <= 1 && Math.abs(done.a.lastY - 164) <= 1);
			drags.push(done.a.dragsAt);
		}
		if (installed && scenario === "editor") {
			// Stay live through the 6-second auto-dismiss and check that updates do not re-arm it.
			await delay(4600);
			rpc("progress", id, { completed: 3, total: 3 });
			await delay(500);
		}
		const retired = rpc("prepare-exit", id);
		assert.equal(retired.state, "retiring");
		assert.equal(retired.interruptions, 0);
		rpc("key", id, { target, code: 0 }, "CONTROL_REVOKED");
		log(scenario, { round, display: attached.display, chars: done.a.text.length, keys: done.keys, dragSteps: done.a.dragsAt.length });
	} finally {
		await peer.close();
	}
	const closed = rpc("close", id);
	owned.delete(id);
	assert(closed.closed && closed.reusable);
	rpc("status", id, {}, "SESSION_NOT_FOUND");
	const idle = rpc("list");
	assert.equal(idle.sessions.length, 0);
	assert.equal(idle.reservations.length, 1);
	const { bounds } = batch.workspace;
	assert.equal(idle.pixels, bounds.width * bounds.height * 4);
	assert.equal(rpc("status", batch.session).state, "idle");
}

async function testDialogs() {
	const service = await start(tool, "service");
	const seat = await start(tool, "seat");
	for (const kind of ["dialog", "emptyDialog", "sheet"]) {
		const task = rpc("open", undefined, { task: kind, executable: tool, strict: true, ...area });
		const peer = await start(tool, "peer", task.display);
		try {
			const initial = await document(peer);
			const { windows } = rpc("attach", task.session, { pid: peer.pid, window: initial.a.id });
			await peer.ask(kind);
			if (kind === "emptyDialog") {
				// Same as the sharing badge of a busy app. It can't ask anything until it has a button.
				await delay(2500);
				assert.equal(rpc("status", task.session).state, "running", kind);
				await peer.ask("fillDialog");
			}
			// The agent answers it. A sheet belongs to its window, any other dialog is a window of its own.
			let state = rpc("status", task.session);
			for (let i = 0; i < 40 && kind !== "sheet" && !state.windows.some((w) => w.dialog); i++) {
				await delay(100);
				state = rpc("status", task.session);
			}
			assert.equal(state.state, "running", kind);
			const target = kind === "sheet" ? windows[0] : state.windows.find((w) => w.dialog);
			assert(target, kind + " has no target");
			const { controls } = rpc("controls", task.session, { target: target.target });
			const button = controls.find((c) => c.role === "AXButton");
			assert(button, kind + " has no button");
			rpc("press", task.session, { target: target.target, control: button.control });
			assert.equal(rpc("status", task.session).state, "running", kind);
			log("answered", { kind });
		} finally { await peer.close(); }
		assert(rpc("close", task.session).closed);
	}
	assert.equal(rpc("list").pixels, 0);
	await seat.close();
	await service.close();
	assert(!existsSync(socket));
}

async function testPreview() {
	const helper = join(bin, "MenuVisibility");
	assert(existsSync(helper), "Compile MenuVisibility next to DesktopProbe first");
	const idle = rpc("list");
	assert.equal(idle.sessions.length + idle.reservations.length + idle.parked.length + idle.pixels, 0);
	// The editor uses the peer's binary. Start it first, or it counts as the peer.
	const seat = await start(tool, "seat");
	const task = rpc("open", undefined, { task: "Menu preview", executable: tool, strict: true, ...area });
	owned.add(task.session);
	const peer = await start(tool, "peer", task.display);
	try {
		const initial = await document(peer);
		rpc("attach", task.session, { pid: peer.pid, window: initial.a.id });
		// Wait for the automatic banner to leave before testing the manual path.
		await delay(6500);
		for (let i = 1; i <= 2; i++) {
			const before = await seat.ask("state");
			assert(before.active && before.key && before.first);
			execFileSync(helper, ["--preview", String(seat.pid)], { timeout: 15000, stdio: "inherit" });
			await delay(350);
			const after = await seat.ask("state");
			assert(after.active && after.key && after.first);
			const target = await document(peer);
			assert.equal(target.a.text, "");
			assert.equal(target.keys + target.keyUps + target.activations, 0);
			assert.equal(target.a.downs + target.a.ups + target.a.dragsAt.length + target.a.scrolls, 0);
			assert(target.unchanged);
			const status = rpc("status", task.session);
			assert.equal(status.state, "running");
			assert.equal(status.interruptions, 0);
			log("preview", { round: i, before, after });
		}
		rpc("prepare-exit", task.session);
	} finally {
		await peer.close();
		await seat.close();
	}
	assert(rpc("close", task.session).closed);
	owned.delete(task.session);
	assert.equal(rpc("list").pixels, 0);
}

async function test() {
	const service = installed ? null : await start(tool, "service");
	if (installed) {
		const idle = rpc("list");
		assert.equal(idle.sessions.length + idle.reservations.length + idle.parked.length + idle.pixels, 0);
	}
	const batch = rpc("reserve", undefined, { task: "Background tests", executable: tool, ...area, ttl: 90 });
	owned.add(batch.session);
	assert.equal(batch.state, "idle");
	rpc("click", batch.session, {}, "INVALID_SCOPE");
	rpc("acquire", batch.session, { task: "wrong", executable: cli }, "INSTANCE_MISMATCH");
	const seat = await start(tool, "seat");
	for (let index = 0; index < 40; index++) {
		const s = await seat.ask("state");
		if (s.active && s.first && s.key) break;
		await delay(100);
	}
	await delay(500);
	await seat.ask("begin", { moving: true, banners });
	let audit: Seat & Timeline & { dragsAt: number[]; bannerTimes: number[]; bannerChangedFrames: number; bannerGridPoints: number };
	try {
		for (let i = 1; i <= rounds; i++) {
			await runCase(seat, batch, i, "editor");
			await runCase(seat, batch, i, "layout");
			if (installed) await delay(400);
		}
	} finally {
		audit = await seat.ask<typeof audit>("finish");
		const { keysAt, clicksAt, movesAt, shiftAt, dragsAt, ...stats } = audit;
		log("foreground", stats);
	}
	verifySeat(audit, true);
	if (installed) {
		if (banners) assert(audit.bannerChangedFrames > 0 && audit.bannerGridPoints > 0 && audit.bannerGridPoints < 130);
		assert.equal(audit.bannerTimes.length, banners ? 4 * rounds : 0);
		for (let i = 0; i < audit.bannerTimes.length; i += 2) {
			const [start, end] = audit.bannerTimes.slice(i, i+2);
			assert(end - start > 500 && end - start < 6800);
			if (i % 4 === 0) assert(end - start > 5400);
			const during = (times: number[]) => times.filter(t => start <= t && t <= end).length;
			const overlap = {keys:during(audit.keysAt), moves:during(audit.movesAt), drags:during(audit.dragsAt)};
			assert(overlap.keys > 0 && overlap.moves > 0 && overlap.drags > 0);
			log("visible", {ms:end-start, ...overlap});
		}
	}
	assert.equal(sessions.size, rounds * 2);
	assert.equal(processes.size, rounds * 2);
	for (const [i, times] of timings.entries()) {
		const drag = drags[i];
		const simultaneous = audit.dragsAt.filter(t => t >= drag[0] && t <= drag.at(-1)!).length;
		assert(simultaneous > 0, "No simultaneous drag in round " + (i+1));
		log("overlap", { round: i + 1, ...verifyOverlap(audit, times), simultaneous });
	}
	// An abandoned grant cannot be reused even after the peer slot becomes idle.
	const abandoned = rpc("acquire", batch.session, { task: "abandon", executable: tool });
	owned.add(abandoned.session);
	assert.equal(rpc("close", abandoned.session).reusable, false);
	owned.delete(abandoned.session);
	rpc("acquire", batch.session, { task: "after-stop", executable: tool }, "RESERVATION_REVOKED");
	assert(rpc("close", batch.session).closed);
	owned.delete(batch.session);
	const final = rpc("list");
	assert.equal(final.sessions.length + final.parked.length + final.reservations.length + final.pixels, 0);
	assert.equal(rpc("recovery").pending.length, 0);
	await seat.close();
	if (service) {
		await service.close();
		assert(!existsSync(socket));
	}
	log("passed", { rounds, processes: processes.size, displays: 1, slotsAfter: 0 });
}

try {
	if (dialogs) await testDialogs();
	else if (preview) await testPreview();
	else await test();
} catch (error) {
	const failures: unknown[] = [error];
	for (const close of [...pending].reverse()) {
		try { await close(); } catch (e) { failures.push(e); }
	}
	if (installed) for (const id of [...owned].reverse()) {
		try { rpc("close", id); } catch (e) { failures.push(e); }
	}
	throw new AggregateError(failures, "Desktop regression failed");
}
