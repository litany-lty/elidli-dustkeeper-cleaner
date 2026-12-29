package main

import (
	"encoding/json"
	"io"
	"time"

	"dustkeeper/internal/forage"
)

// This is the sole dispatch shared by the agent interfaces. It cannot enter
// run(), select another command, choose a home or pass additional CLI flags.
func findAssist(args map[string]string) (*forage.AssistReport, error) {
	scope, query, budget := "all", "", 65*time.Second
	for key, value := range args {
		if value == "" {
			return nil, forage.ErrAssistInput
		}
		switch key {
		case "scope":
			scope = value
		case "query":
			query = value
		case "budget":
			var err error
			budget, err = time.ParseDuration(value)
			if err != nil {
				return nil, forage.ErrAssistInput
			}
		default:
			return nil, forage.ErrAssistInput
		}
	}
	if (scope == "savings" || scope == "legacy") && args["budget"] == "" {
		budget = 2 * time.Minute
	}
	return forage.Assist(scope, query, budget)
}

func runAssist(args []string, out io.Writer) int {
	invalid := func() int {
		_ = json.NewEncoder(out).Encode(map[string]string{"error": forage.ErrAssistInput.Error()})
		return 2
	}
	// No aliases, positional arguments, separators, repeated options,
	// boolean overrides or implicit value handling by flag.FlagSet.
	hasJSON := false
	params := map[string]string{}
	for len(args) > 0 {
		switch args[0] {
		case "--json":
			if hasJSON {
				return invalid()
			}
			hasJSON = true
			args = args[1:]
		case "--scope", "--query", "--budget":
			if len(args) < 2 {
				return invalid()
			}
			key := args[0][2:]
			if _, duplicate := params[key]; duplicate {
				return invalid()
			}
			params[key] = args[1]
			args = args[2:]
		default:
			return invalid()
		}
	}
	if !hasJSON {
		return invalid()
	}
	report, err := findAssist(params)
	if err == forage.ErrAssistInput {
		return invalid()
	}
	if err != nil {
		return fail(out, io.Discard, true, err)
	}
	if json.NewEncoder(out).Encode(report) != nil {
		return 1
	}
	return 0
}
