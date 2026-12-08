package harness

import (
	"context"
	"encoding/json"
	"iter"
	"testing"
	"time"

	"github.com/Autumn-27/norma/llm"
	"github.com/Autumn-27/norma/permission"
	"github.com/Autumn-27/norma/tool"
)

// Regression: when the soft run budget expires while the model is still streaming,
// the tool calls that arrive afterwards must still run (bounded by a grace), not be
// killed on an already-canceled tool context and reported as "interrupted" at 0 ms.
// This is the failure mode that made pip/curl commands appear blocked after a long
// local-model generation.
func TestToolEmittedAfterSoftBudgetRunsWithGrace(t *testing.T) {
	const budget = 200 * time.Millisecond
	const streamDelay = 600 * time.Millisecond

	ran := make(chan string, 1)
	record := tool.Build(tool.Spec{
		Name:   "record_late",
		Schema: map[string]any{"type": "object"},
		Run: func(context.Context, json.RawMessage, *tool.ToolContext) (tool.Result, error) {
			ran <- "late-ok"
			return tool.Text("late-ok"), nil
		},
	})

	calls := 0
	call := func(context.Context, llm.CompletionRequest) iter.Seq2[llm.StreamEvent, error] {
		calls++
		turn := calls
		return func(yield func(llm.StreamEvent, error) bool) {
			if turn == 1 {
				// The budget expires during this sleep; the tool_use arrives after it.
				time.Sleep(streamDelay)
				for _, ev := range toolTurn("late", "record_late", `{}`) {
					if !yield(ev, nil) {
						return
					}
				}
				return
			}
			for _, ev := range textTurn("settled") {
				if !yield(ev, nil) {
					return
				}
			}
		}
	}

	term := drain(t, QueryInput{
		Messages:       []llm.Message{llm.UserText("go")},
		Tools:          tool.NewRegistry(record),
		PermissionMode: permission.ModeBypass,
		WorkingDir:     t.TempDir(),
		MaxDuration:    budget,
		Settlement:     &Settlement{Prompt: "SETTLE_LATE_TOOL"},
	}, QueryDeps{CallModel: call})

	if term.Reason != ReasonTimeout {
		t.Fatalf("reason=%v, want ReasonTimeout", term.Reason)
	}
	select {
	case got := <-ran:
		if got != "late-ok" {
			t.Fatalf("tool result=%q", got)
		}
	default:
		t.Fatal("tool emitted after the soft budget never ran")
	}

	for _, msg := range term.Messages {
		for _, block := range msg.Content {
			if block.Type == llm.BlockToolResult && block.ToolUseID == "late" {
				if block.IsError {
					t.Fatalf("late tool was marked as an error: %+v", block.Content)
				}
				return
			}
		}
	}
	t.Fatal("missing late tool result")
}

// A queued tool that never started must not be reported as an interrupted
// execution; the distinct message lets the agent/host see it was never run.
func TestQueuedToolReportsNotExecuted(t *testing.T) {
	e := &streamExec{}
	e.tools = []*tracked{{block: llm.ContentBlock{Type: llm.BlockToolUse, ID: "q"}, status: stQueued}}
	got := syntheticToolMessage(stQueued, "tool execution interrupted")
	if got != "tool not executed: the run ended before it started" {
		t.Fatalf("queued message=%q", got)
	}
	if got := syntheticToolMessage(stExecuting, "tool execution interrupted"); got != "tool execution interrupted" {
		t.Fatalf("executing message=%q", got)
	}
}
