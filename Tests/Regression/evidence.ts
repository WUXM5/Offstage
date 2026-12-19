import assert from "node:assert/strict";

export type Seat = {
	displayChanges: number; foregroundGeometryChanges: number; displaySamples?: object[];
	samples: number; maxGapMs: number; frames: number; changedFrames: number; frameErrors: number; maxFrameGapMs: number;
	frontChanges: number; keyLosses: number; front: boolean; onMain: number; probeErrors: number; tapDrops: number;
	cursorJumps: number; foreignEvents: number; sentMoves: number; observedMoves: number; sentClicks: number; sentDragSteps: number;
	downs: number; ups: number; shiftHolds: number; sentChars: number; actualChars: number;
	keyDowns: number; keyUps: number; exactText: boolean; modifiedKeys: number; clipboardDelta: number;
};

export type Timeline = { keysAt: number[]; movesAt: number[]; clicksAt: number[]; shiftAt: number[] };

// Never qualify a concurrent trial on activity before or after the actual target input.
export function verifyOverlap(user: Timeline, target: number[]) {
	assert(target.length >= 2 && target[0] < target.at(-1)!, "Missing target key times");
	const overlaps = (times: number[]) => times.filter((t) => t >= target[0] && t <= target.at(-1)!).length;
	const { shiftAt } = user;
	assert(shiftAt.length >= 2 && shiftAt.length % 2 === 0, "Unbalanced foreground modifiers");
	const shifted = target.filter((t) => shiftAt.some((start, i) => i % 2 === 0 && t >= start && t < shiftAt[i + 1])).length;
	const result = { keys: overlaps(user.keysAt), moves: overlaps(user.movesAt), clicks: overlaps(user.clicksAt), shifted };
	assert(result.keys && result.moves && result.clicks && result.shifted, "Incomplete input overlap: " + JSON.stringify(result));
	return result;
}

// A sampling gap is a loss of evidence, even if both ends are clean.
export function verifySeat(s: Seat, moving: boolean) {
	assert(s.front && s.exactText, "Foreground or editor text changed");
	for (const name of ["displayChanges", "foregroundGeometryChanges", "frontChanges", "keyLosses", "onMain", "probeErrors", "cursorJumps", "foreignEvents",
		"changedFrames", "tapDrops", "frameErrors", "modifiedKeys", "clipboardDelta"] as const) {
		assert.equal(s[name], 0, name);
	}
	assert(s.samples >= 50 && s.frames >= 5 && s.maxGapMs < 250 && s.maxFrameGapMs < 500, "Incomplete observation");
	assert.equal(s.actualChars, s.sentChars);
	assert.equal(s.keyDowns, s.sentChars);
	assert.equal(s.keyUps, s.sentChars);
	assert.equal(s.downs, s.sentClicks);
	assert.equal(s.ups, s.sentClicks);
	if (moving) {
		assert(s.sentChars >= 3 && s.observedMoves >= 10 && s.sentMoves >= 10 && s.sentClicks >= 1 && s.shiftHolds >= 1,
			"No simultaneous keyboard/mouse coverage");
	} else {
		assert.equal(s.sentChars + s.sentMoves + s.sentClicks, 0);
	}
}
