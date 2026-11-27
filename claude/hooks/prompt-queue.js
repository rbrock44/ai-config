#!/usr/bin/env node
// Stop hook: once a session has nothing left to do, point it at the prompt queue.
//
// Fires every time Claude ends a turn. If prompts are waiting in the queue, it blocks the stop
// and tells Claude to work them. One session works the queue at a time (.worker.json lock).
// If Claude stops again without the queue moving - it is waiting on the user, or declined -
// the stop is let through and the lock released, so the session never loops.
//
// Queue: PROMPT_QUEUE_DIR, default C:/workspace/.prompt-queue (written by queue-prompt.ps1).

const fs = require('fs');
const path = require('path');

const QUEUE_DIR = process.env.PROMPT_QUEUE_DIR || 'C:/workspace/.prompt-queue';
const LOCK = path.join(QUEUE_DIR, '.worker.json');
const STALE_MS = 30 * 60 * 1000;

const allow = () => process.exit(0);

function count(dir) {
  try {
    return fs.readdirSync(path.join(QUEUE_DIR, dir)).filter((f) => f.endsWith('.md')).length;
  } catch {
    return 0;
  }
}

function readLock() {
  try {
    return JSON.parse(fs.readFileSync(LOCK, 'utf8'));
  } catch {
    return null;
  }
}

function releaseIfMine(session) {
  const lock = readLock();
  if (lock && lock.session === session) fs.rmSync(LOCK, { force: true });
}

let raw = '';
process.stdin.on('data', (d) => (raw += d));
process.stdin.on('end', () => {
  let input;
  try {
    input = JSON.parse(raw);
  } catch {
    return allow();
  }
  const session = input.session_id;
  const pending = count('pending');

  if (!session || pending === 0) {
    if (session) releaseIfMine(session);
    return allow();
  }

  const lock = readLock();
  const now = Date.now();
  const otherWorker = lock && lock.session !== session && now - lock.updated < STALE_MS;
  if (otherWorker) return allow();

  // Second stop in a row with the queue unchanged: Claude chose to stop. Let it.
  const snapshot = `${pending}/${count('working')}`;
  if (input.stop_hook_active && lock && lock.session === session && lock.snapshot === snapshot) {
    releaseIfMine(session);
    return allow();
  }

  fs.writeFileSync(LOCK, JSON.stringify({ session, updated: now, snapshot }));

  const reason = [
    `${pending} queued prompt(s) waiting in ${QUEUE_DIR}/pending.`,
    'If anything from this session is still unfinished, or you are waiting on the user for an',
    'answer or approval, stop now and leave the queue alone - it will be offered again later.',
    `Otherwise read ${QUEUE_DIR}/README.md and work the queue, one prompt at a time.`,
    `Your session id is ${session} - claim with -Worker session:${session} -Session ${session}.`,
  ].join(' ');

  process.stdout.write(JSON.stringify({ decision: 'block', reason }));
  allow();
});
