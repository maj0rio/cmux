extension CMUXCLI {
    static let piExtensionSourcePart2 = #"""
async function sendHook(
  dispatcher: PiCmuxCommandDispatcher,
  subcommand: string,
  context: PiExtensionContextSnapshot,
  extra: HookExtra = {},
): Promise<boolean> {
  if (process.env.CMUX_PI_HOOKS_DISABLED === "1") return true;
  const sessionId = context.sessionId;
  if (!sessionId) return true;
  const target = surfaceTargetArgs(dispatcher, sessionId);
  if (!target) return !firstString(process.env.CMUX_PANEL_ID);

  const cwd = context.cwd;
  const payload: HookExtra = {
    session_id: sessionId,
    cwd,
    hook_event_name: eventName(subcommand),
    event: eventName(subcommand),
    ...extra,
  };
  const result = await dispatcher.run(
    ["hooks", "pi", subcommand, ...target],
    cwd,
    JSON.stringify(payload),
    context,
  );
  if (result.ok) rememberSurfaceTarget(dispatcher, sessionId, result);
  return result.ok;
}

const resolvedSurfaceTargets = new WeakMap<PiCmuxCommandDispatcher, Map<string, string[]>>();

function surfaceTargetsFor(dispatcher: PiCmuxCommandDispatcher): Map<string, string[]> {
  let targets = resolvedSurfaceTargets.get(dispatcher);
  if (!targets) {
    targets = new Map();
    resolvedSurfaceTargets.set(dispatcher, targets);
  }
  return targets;
}

function surfaceTargetArgs(dispatcher: PiCmuxCommandDispatcher, sessionId: string): string[] | null {
  const resolved = surfaceTargetsFor(dispatcher).get(sessionId);
  if (resolved) return [...resolved];
  const surfaceId = firstString(process.env.CMUX_SURFACE_ID);
  if (!surfaceId) return null;
  const args: string[] = [];
  const workspaceId = firstString(process.env.CMUX_WORKSPACE_ID);
  if (workspaceId) args.push("--workspace", workspaceId);
  args.push("--surface", surfaceId);
  return args;
}

function rememberSurfaceTarget(
  dispatcher: PiCmuxCommandDispatcher,
  sessionId: string,
  result: CommandResult,
): void {
  const payload = parseJSONOutput(result);
  const workspaceId = firstString(payload?.workspace_id);
  const surfaceId = firstString(payload?.surface_id);
  if (!workspaceId || !surfaceId) return;
  surfaceTargetsFor(dispatcher).set(
    sessionId,
    ["--workspace", workspaceId, "--surface", surfaceId],
  );
}

function releaseSessionRuntime(
  dispatcher: PiCmuxCommandDispatcher,
  sessionStates: Map<string, SessionState>,
  sessionId: string,
): void {
  dispatcher.releaseSession(sessionId);
  sessionStates.delete(sessionId);
  surfaceTargetsFor(dispatcher).delete(sessionId);
}

function parseJSONOutput(result: CommandResult): Record<string, unknown> | null {
  if (!result.ok) return null;
  try {
    const parsed = JSON.parse(result.stdout);
    return parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed as Record<string, unknown> : null;
  } catch (_) {
    return null;
  }
}

async function clearResumeBinding(
  dispatcher: PiCmuxCommandDispatcher,
  context: PiExtensionContextSnapshot,
  sessionId: string,
): Promise<void> {
  if (process.env.CMUX_PI_HOOKS_DISABLED === "1") return;
  const target = surfaceTargetArgs(dispatcher, sessionId);
  if (!target) return;
  const cwd = context.cwd;
  await dispatcher.run([
    "--json",
    "surface",
    "resume",
    "clear",
    ...target,
    "--checkpoint-id",
    sessionId,
    "--source",
    "agent-hook",
  ], cwd, undefined, context);
}

type PiFeedEventName =
  | "PreToolUse"
  | "PostToolUse"
  | "PreCompact"
  | "PostCompact"
  | "SubagentStart"
  | "SubagentStop";

const subagentToolNames = new Set([
  "subagent",
  "team_spawn",
  "superpowers_dispatch",
  // Mirrors the "Task" entry above: spawn-tool names seen across
  // Claude-compatible harnesses. Claude Code renamed its own spawn tool
  // "Task" -> "Agent" in 2.x and both spellings remain in use, and the
  // /subagent/i fallback below matches neither.
  "Task",
  "Agent",
]);

function isSubagentTool(event: unknown): boolean {
  const toolName = firstString(objectValue(event, ["toolName", "tool_name", "name"]));
  return toolName !== null && (subagentToolNames.has(toolName) || /subagent/i.test(toolName));
}

function isTerminalFeedEvent(eventName: PiFeedEventName): boolean {
  return eventName === "PostToolUse" || eventName === "SubagentStop";
}

function prepareFeedDispatch(
  dispatcher: PiCmuxCommandDispatcher,
  sessionStates: Map<string, SessionState>,
  eventName: PiFeedEventName,
  context: PiExtensionContextSnapshot,
  event: unknown,
): (() => void) | undefined {
  if (process.env.CMUX_PI_HOOKS_DISABLED === "1") return undefined;
  const sessionId = context.sessionId;
  if (!sessionId) return undefined;
  if (!dispatcher.canDispatch(sessionId)) return undefined;
  const state = stateFor(sessionStates, sessionId);
  if (state.stopped) return undefined;
  const cwd = context.cwd;
  const toolCallId = firstString(objectValue(event, ["toolCallId", "tool_call_id", "id"]));
  const toolName = firstString(objectValue(event, ["toolName", "tool_name", "name"]));
  const turnId = currentTurnId(sessionStates, sessionId, event);
  const toolInput = objectValue(event, ["args", "input"]);
  const terminal = isTerminalFeedEvent(eventName);
  const toolResult = terminal
    ? objectValue(event, ["result", "details", "content"])
    : undefined;
  const isError = terminal ? objectValue(event, ["isError", "is_error"]) : undefined;
  return () => {
    const target = surfaceTargetArgs(dispatcher, sessionId);
    if (!target) return;

    // Pi invokes tool lifecycle handlers on its UI event loop. Keep those
    // callbacks lightweight by traversing and bounding tool payloads only in
    // the already-detached lifecycle task.
    const projectionState: PiFeedProjectionState = { remainingNodes: 48, seen: new WeakSet() };
    const payload: HookExtra = {
      session_id: utf8Prefix(sessionId, 256),
      cwd: utf8Prefix(cwd, 2048),
      hook_event_name: eventName,
      event: eventName,
      turn_id: utf8Prefix(turnId, 256),
    };
    const boundedToolCallId = utf8Prefix(toolCallId, 256);
    if (boundedToolCallId !== undefined) payload.tool_call_id = boundedToolCallId;
    const boundedToolName = utf8Prefix(toolName, 256);
    if (boundedToolName !== undefined) payload.tool_name = boundedToolName;
    if (toolInput !== undefined) payload.tool_input = projectPiFeedValue(toolInput, projectionState);
    if (toolResult !== undefined) {
      payload.tool_result = projectPiFeedValue(toolResult, projectionState, 0, false);
    }
    if (isError !== undefined) payload.is_error = projectPiFeedValue(isError, projectionState);
    dispatcher.enqueueFeed(`${sessionId}:${toolCallId || toolName || "unknown"}`, {
      args: ["hooks", "feed", "--source", "pi", "--event", eventName, ...target],
      cwd,
      payload,
      context,
      terminal,
      onFailure: () => { state.feedDeliveryFailed = true; },
    });
  };
}

async function warnFeedDeliveryDropped(
  context: PiExtensionContextSnapshot,
  sessionId: string,
): Promise<void> {
  await warn(context, "cmux feed delivery dropped", {
    session_id: sessionId,
    hook_name: "feed",
    reason: "dispatch-dropped",
  });
}

async function publishPendingCompletion(
  dispatcher: PiCmuxCommandDispatcher,
  sessionStates: Map<string, SessionState>,
  context: PiExtensionContextSnapshot,
  sessionId: string,
  completion: PendingCompletion,
): Promise<void> {
  await dispatcher.finishFeedForSession(sessionId);
  const state = stateFor(sessionStates, sessionId);
  const feedDelivered = !state.feedDeliveryFailed;
  state.feedDeliveryFailed = false;
  if (!feedDelivered) await warnFeedDeliveryDropped(context, sessionId);
  const stopPayload: HookExtra = {
    last_assistant_message: completion.lastAssistantMessage,
    turn_id: completion.turnId,
  };
  if (completion.suppressNotification) {
    // Stop normally creates cmux's native fallback notification when no explicit
    // notification was routed. Mark intentional interruption as already handled.
    stopPayload.cmux_notification_routed = true;
  } else if (feedDelivered) {
    const notificationRouted = await sendHook(dispatcher, "notification", context, {
      message: completion.lastAssistantMessage || "Task completed",
      turn_id: completion.turnId,
      notification: { type: completion.notificationType },
    });
    if (notificationRouted) stopPayload.cmux_notification_routed = true;
  }
  await sendHook(dispatcher, "stop", context, stopPayload);
}

// A stalled lifecycle hook may run for its full configured timeout while Pi
// keeps emitting tool events. Bound the pending tasks a session can stack
// behind it so bursts cannot pin unbounded event payloads: droppable Feed
// preparation is shed first and surfaces as a dropped delivery at completion.
const maximumPiLifecycleBacklogTasks = 32;

interface PiLifecycleQueue {
  enqueue(
    sessionId: string,
    context: PiExtensionContextSnapshot,
    operation: () => Promise<unknown> | unknown,
  ): Promise<void>;
  tryEnqueue(
    sessionId: string,
    context: PiExtensionContextSnapshot,
    operation: () => Promise<unknown> | unknown,
  ): boolean;
}

function createPiLifecycleQueue(): PiLifecycleQueue {
  const tails = new Map<string, Promise<void>>();
  const pendingCounts = new Map<string, number>();
  const enqueue = (
    sessionId: string,
    context: PiExtensionContextSnapshot,
    operation: () => Promise<unknown> | unknown,
  ): Promise<void> => {
    pendingCounts.set(sessionId, (pendingCounts.get(sessionId) || 0) + 1);
    const previous = tails.get(sessionId) || Promise.resolve();
    let tracked: Promise<void>;
    tracked = previous
      .then(operation)
      .then(() => undefined)
      .catch((error) => {
        const errorMessage = error instanceof Error ? error.message : undefined;
        return warn(context, "cmux lifecycle task failed", {
          hook_name: "lifecycle-task",
          reason: "extension-error",
          error_available: error !== undefined,
          error_message: utf8Prefix(errorMessage, 512),
        });
      })
      .finally(() => {
        const remaining = (pendingCounts.get(sessionId) || 1) - 1;
        if (remaining > 0) pendingCounts.set(sessionId, remaining);
        else pendingCounts.delete(sessionId);
        if (tails.get(sessionId) === tracked) tails.delete(sessionId);
      });
    tails.set(sessionId, tracked);
    return tracked;
  };
  return {
    enqueue,
    tryEnqueue(sessionId, context, operation) {
      if ((pendingCounts.get(sessionId) || 0) >= maximumPiLifecycleBacklogTasks) return false;
      void enqueue(sessionId, context, operation);
      return true;
    },
  };
}

// The wait hook uses the same short-lived socket polls as Claude. It returns
// one deferred lease on stdout. Never put message bodies in argv, the prompt
// editor, or sendUserMessage (which would identify the sender as the user).
function piInbox(pi: ExtensionAPI, dispatcher: PiCmuxCommandDispatcher, context: PiExtensionContextSnapshot) {
  const surface = firstString(process.env.CMUX_SURFACE_ID);
  const inherited = process.env.CMUX_PI_INBOX_SURFACE;
  if (!surface || inherited?.toLowerCase() === surface.toLowerCase() ||
      process.env.CMUX_PI_HOOKS_DISABLED === "1" || !process.env.CMUX_SOCKET_PATH?.startsWith("/")) return;
  process.env.CMUX_PI_INBOX_SURFACE = surface;
  const pollerKey = randomUUID();
  const delivered = new Set<string>();
  const unread = new Set<string>();
  let pending: { nonce: string; lease: string; ids: string[] } | undefined;
  let stopped = false;
  let cancel: (() => void) | undefined;

  const rpc = (method: string, params: HookExtra) => dispatcher.run(
    ["rpc", method, JSON.stringify(params)], context.cwd, undefined, context,
  );
  const acknowledge = async (lease: string) => {
    // A follow-up can spend longer than the lease lifetime behind a tool.
    // Remember accepted ids until the store confirms delivery, so an expired
    // lease mixed with fresh messages cannot trigger the same turn again.
    const result = parseJSONOutput(await rpc("agent.message.ack", {
      surface_id: surface, poller_key: pollerKey, lease_id: lease, via: "pi.wake",
    }));
    if (Array.isArray(result?.messages)) {
      for (const message of result.messages) delivered.delete(message.id);
    }
    wait(false);
  };
  const wait = (register: boolean) => {
    if (stopped || !dispatcher.canDispatch(context.sessionId)) return;
    const child = spawn(cmuxExecutable(), ["hooks", "pi", "inbox-wait"], {
      env: hookEnvironment(context.cwd, true), stdio: ["pipe", "pipe", "ignore"],
    });
    cancel = () => child.kill();
    child.on("error", () => {});
    child.stdin.on("error", () => {});
    let output = "";
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      if (output.length + chunk.length > 8 * 1024 * 1024) child.kill();
      else output += chunk;
    });
    child.on("close", (code) => {
      cancel = undefined;
      if (stopped || code !== 0 || !output || !dispatcher.canDispatch(context.sessionId)) return;
      try {
        const claim = JSON.parse(output);
        if (claim.surface_id?.toLowerCase() !== surface.toLowerCase() || !firstString(claim.lease_id) ||
            !Array.isArray(claim.messages) || !claim.messages.length) return;
        const fresh = new Map<string, string>();
        for (const message of claim.messages) {
          if (!firstString(message.id) || !firstString(message.text)) return;
          if (!delivered.has(message.id)) fresh.set(message.id, message.text);
        }
        if (!fresh.size) { void acknowledge(claim.lease_id); return; }
        pending = { nonce: randomUUID(), lease: claim.lease_id, ids: [...fresh.keys()] };
        pi.sendMessage({
          customType: "cmux-agent-message", display: true,
          content: [...fresh.values()].join("\n\n"), details: { delivery: pending.nonce },
        }, { triggerTurn: true, deliverAs: "followUp" });
      } catch (_) {
        // A failed handoff must leave the messages queued, not acknowledge them.
        pending = undefined;
        wait(false);
      }
    });
    child.stdin.end(JSON.stringify({ poller_key: pollerKey, register }));
  };
  return {
    start() { wait(true); },
    received(message: unknown) {
      if (!pending || objectValue(message, ["role"]) !== "custom" ||
          objectValue(message, ["customType"]) !== "cmux-agent-message" ||
          objectValue(objectValue(message, ["details"]), ["delivery"]) !== pending.nonce) return;
      const { ids, lease } = pending;
      pending = undefined;
      for (const id of ids) { delivered.add(id); unread.add(id); }
      void acknowledge(lease);
    },
    settled(discardedFollowUp = false) {
      if (pending && discardedFollowUp) {
        // An abort can discard a queued follow-up before message_start. Do
        // not acknowledge it. Resume waiting for this or another live lease.
        pending = undefined;
        wait(false);
      }
      if (!unread.size) return;
      const ids = [...unread];
      unread.clear();
      void rpc("agent.message.mark_read", { ids }).then((result) => {
        const read = parseJSONOutput(result)?.read;
        if (Array.isArray(read)) for (const id of read) delivered.delete(id);
      });
    },
    stop() {
      stopped = true;
      cancel?.();
      if (inherited === undefined) delete process.env.CMUX_PI_INBOX_SURFACE;
      else process.env.CMUX_PI_INBOX_SURFACE = inherited;
    },
  };
}

export default function cmuxPiSessionExtension(pi: ExtensionAPI) {
  const dispatcher = new PiCmuxCommandDispatcher();
  const sessionStates = new Map<string, SessionState>();
  const lifecycleTasks = createPiLifecycleQueue();
  let restorePiUIDialogHooks: (() => void) | undefined;
  let inbox: ReturnType<typeof piInbox>;

  const enqueueLifecycleTask = (
    sessionId: string,
    context: PiExtensionContextSnapshot,
    operation: () => Promise<unknown> | unknown,
  ): Promise<void> => lifecycleTasks.enqueue(sessionId, context, operation);

  pi.on("session_start", (_event, ctx) => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (sessionId) {
      const state = stateFor(sessionStates, sessionId);
      state.pendingCompletion = undefined;
      state.feedDeliveryFailed = false;
      state.stopped = false;
      state.toolCommands.clear();
    }
    restorePiUIDialogHooks?.();
    restorePiUIDialogHooks = installPiUIDialogHooks(
      dispatcher,
      sessionStates,
      ctx,
      enqueueLifecycleTask,
    );
    inbox?.stop();
    // RPC sessions also have a UI. Only a terminal session may own the inbox.
    const receiver = sessionId && ctx.mode === "tui" && ctx.hasUI ? piInbox(pi, dispatcher, context) : undefined;
    inbox = receiver;
    if (!sessionId) return;
    enqueueLifecycleTask(sessionId, context, async () => {
      await sendHook(dispatcher, "session-start", context);
      receiver?.start();
      await publishPiWorkspaceMetadata(dispatcher, context, sessionId);
    });
  });

  pi.on("message_start", (event) => {
    // sendMessage returns void even if the run subsequently fails to start.
    // Acknowledge only after Pi actually consumes our custom message.
    inbox?.received(event.message);
  });

  pi.on("before_agent_start", (event, ctx) => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (!sessionId) return;
    const turnId = beginTurn(sessionStates, sessionId, event);
    enqueueLifecycleTask(sessionId, context, () => (
      sendHook(dispatcher, "prompt-submit", context, { prompt: event.prompt, turn_id: turnId })
    ));
  });

  pi.on("agent_start", (event, ctx) => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (!sessionId) return;
    // Idle sendMessage({ triggerTurn: true }) skips before_agent_start.
    // Normal prompts, retries, and queued continuations already own a turn;
    // keep that ID and its pending completion until agent_settled claims it.
    if (stateFor(sessionStates, sessionId).activeTurnId) return;
    const turnId = beginTurn(sessionStates, sessionId, event);
    enqueueLifecycleTask(sessionId, context, () => (
      sendHook(dispatcher, "prompt-submit", context, { turn_id: turnId })
    ));
  });

  const enqueueFeed = (
    eventName: PiFeedEventName,
    event: unknown,
    ctx: ExtensionContext,
  ): void => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (!sessionId) return;
    const dispatch = prepareFeedDispatch(dispatcher, sessionStates, eventName, context, event);
    if (!dispatch) return;
    if (!lifecycleTasks.tryEnqueue(sessionId, context, dispatch)) {
      // A shed completion must fail visibly instead of reporting delivery.
      if (isTerminalFeedEvent(eventName)) stateFor(sessionStates, sessionId).feedDeliveryFailed = true;
    }
  };

  pi.on("tool_execution_start", (event, ctx) => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    const toolCallId = firstString(objectValue(event, ["toolCallId", "tool_call_id", "id"]));
    const command = piToolCommand(event);
    if (sessionId && toolCallId && command) {
      stateFor(sessionStates, sessionId).toolCommands.set(toolCallId, command);
    }
    enqueueFeed(isSubagentTool(event) ? "SubagentStart" : "PreToolUse", event, ctx);
  });

  pi.on("tool_execution_end", (event, ctx) => {
    enqueueFeed(isSubagentTool(event) ? "SubagentStop" : "PostToolUse", event, ctx);
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    const toolCallId = firstString(objectValue(event, ["toolCallId", "tool_call_id", "id"]));
    const state = sessionId ? stateFor(sessionStates, sessionId) : undefined;
    const command = piToolCommand(event)
      || (toolCallId ? state?.toolCommands.get(toolCallId) : undefined);
    if (toolCallId) state?.toolCommands.delete(toolCallId);
    if (sessionId && command && piGitMetadataCommand(command)) {
      const action = piPullRequestAction(command);
      enqueueLifecycleTask(sessionId, context, async () => {
        await publishPiWorkspaceMetadata(dispatcher, context, sessionId);
        if (action) await publishPiPullRequestHint(dispatcher, context, sessionId, action);
      });
    }
  });

  pi.on("session_before_compact", (event, ctx) => {
    enqueueFeed("PreCompact", event, ctx);
  });

  pi.on("session_compact", (event, ctx) => {
    enqueueFeed("PostCompact", event, ctx);
  });

  pi.on("agent_end", (event, ctx) => {
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (!sessionId) return;
    const state = stateFor(sessionStates, sessionId);
    const assistantCompletion = assistantCompletionFrom(event);
    // Preserve the latest low-level result until Pi confirms no automatic work remains.
    state.pendingCompletion = {
      lastAssistantMessage: assistantCompletion.lastAssistantMessage || state.pendingCompletion?.lastAssistantMessage,
      notificationType: piQuestionLike(assistantCompletion.lastAssistantMessage) ? "question" : (firstString(objectValue(event, ["stopReason", "reason", "terminationReason"])) || "completed"),
      turnId: currentTurnId(sessionStates, sessionId, event),
      suppressNotification: assistantCompletion.suppressNotification,
    };
    // Older Pi versions do not emit agent_settled, so retain their established completion behavior.
    if (!supportsAgentSettled()) {
      inbox?.settled();
      const completion = settleTurn(sessionStates, sessionId);
      if (completion) {
        enqueueLifecycleTask(sessionId, context, () => (
          publishPendingCompletion(dispatcher, sessionStates, context, sessionId, completion)
        ));
      }
    }
  });

  pi.on("agent_settled", (event, ctx) => {
    const context = snapshotContext(ctx);
    const isIdle = ctx.isIdle();
    const sessionId = context.sessionId;
    if (!sessionId || !isIdle) return;
    inbox?.settled(event?.aborted === true && !ctx.hasPendingMessages());
    // Consume pending completion before subprocess calls so duplicate settlement cannot notify twice.
    const completion = settleTurn(sessionStates, sessionId);
    if (completion) {
      enqueueLifecycleTask(sessionId, context, () => (
        publishPendingCompletion(dispatcher, sessionStates, context, sessionId, completion)
      ));
    }
  });

  pi.on("session_shutdown", async (event, ctx) => {
    inbox?.stop();
    inbox = undefined;
    const context = snapshotContext(ctx);
    const sessionId = context.sessionId;
    if (!sessionId) {
      restorePiUIDialogHooks?.();
      restorePiUIDialogHooks = undefined;
      return;
    }
    const state = stateFor(sessionStates, sessionId);
    let stopPayload: HookExtra | undefined;
    if (!state.stopped) {
      const turnId = finishTurn(sessionStates, sessionId, event);
      stopPayload = {
        turn_id: turnId,
        terminationReason: firstString(objectValue(event, ["reason"])) || "session_shutdown",
        // Reload is runtime cleanup, not a completed task. Suppress cmux's fallback notification.
        cmux_notification_routed: objectValue(event, ["reason"]) === "reload",
      };
    }
    await enqueueLifecycleTask(sessionId, context, async () => {
      await dispatcher.finishFeedForSession(sessionId);
      const feedDelivered = !state.feedDeliveryFailed;
      state.feedDeliveryFailed = false;
      if (!feedDelivered) await warnFeedDeliveryDropped(context, sessionId);
      if (stopPayload) await sendHook(dispatcher, "stop", context, stopPayload);
      try {
        await clearResumeBinding(dispatcher, context, sessionId);
      } finally {
        releaseSessionRuntime(dispatcher, sessionStates, sessionId);
      }
    });
    restorePiUIDialogHooks?.();
    restorePiUIDialogHooks = undefined;
  });
}
"""#
}
