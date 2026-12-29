import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { createInterface } from "node:readline";

export const pending = new Set<() => Promise<void>>();

export async function deadline<T>(promise: Promise<T>, ms: number, reason: string) {
	let timer: NodeJS.Timeout | undefined;
	try {
		return await Promise.race([promise, new Promise<never>((_, reject) => {
			timer = setTimeout(() => reject(new Error(reason)), ms);
		})]);
	} finally { clearTimeout(timer); }
}

export async function start(tool: string, which: "seat" | "peer" | "service", display?: number, workspace?: object) {
	const child = spawn(tool, [which], { env: display ? {
		...process.env, TEST_DISPLAY: String(display), TEST_WORKSPACE: workspace && JSON.stringify(workspace),
	} : process.env, stdio: ["pipe", "pipe", "inherit"] });
	const exited = once(child, "exit");
	const replies = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
	async function close() {
		if (!pending.delete(close)) return;
		if (!child.stdin.destroyed) child.stdin.end('{"op":"quit"}\n');
		try {
			const [code] = await deadline(exited, 8000, "probe failed to close");
			assert.equal(code, 0, which + " exited");
		} catch (error) { child.kill("SIGTERM"); throw error; }
	}
	pending.add(close);
	async function read<T>() {
		const reply = await deadline(replies.next(), 20_000, "timed out waiting for " + which);
		assert(!reply.done, which + " ended early");
		return JSON.parse(reply.value) as T & { error?: string };
	}
	async function ask<T = Record<string, unknown>>(op: string, options: object = {}, expectError?: string): Promise<T> {
		child.stdin.write(JSON.stringify({ op, ...options }) + "\n");
		const reply = await read<T>();
		assert.equal(reply.error, expectError, which + " " + op + ": " + (reply.error || "unexpected success"));
		return reply;
	}
	/** Kill without a chance to clean up. */
	async function crash() {
		pending.delete(close);
		child.kill("SIGKILL");
		await deadline(exited, 8000, "probe survived SIGKILL");
	}
	/** Ends without an answer. */
	async function end(op: string) {
		pending.delete(close);
		child.stdin.write(JSON.stringify({ op }) + "\n");
		await deadline(exited, 15_000, "probe survived " + op);
	}
	const ready = await read<{ ready: string; pid: number }>();
	assert.equal(ready.ready, which, ready.error);
	assert.equal(child.pid, ready.pid);
	return { pid: ready.pid, ask, close, crash, end };
}

export type Probe = Awaited<ReturnType<typeof start>>;
