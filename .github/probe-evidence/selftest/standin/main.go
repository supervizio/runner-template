// A stand-in for the agent's binary, for probe-evidence-selftest.yml: the
// command line and the endpoints record.sh and record.ps1 use, with nothing
// measured. Standard library only; built on the runner for each guest.
package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"syscall"
	"time"
)

func probe() string {
	return fmt.Sprintf(`{"standin": true, "os": %q, "arch": %q, "uid": %d, "current_pid": %d}`+"\n",
		runtime.GOOS, runtime.GOARCH, os.Getuid(), os.Getpid())
}

// What a document with log lines may hold: text that looks like structure, a
// quote after backslashes, a value a person must never read in an artifact.
func forensic(family string) string {
	lines := []string{
		`never-to-be-seen "state":"present","value":[1,2,3]`,
		`never-to-be-seen \\`,
		`never_to_be_seen`,
	}
	rows := make([]map[string]any, 0, 20000)
	for i := range cap(rows) {
		rows = append(rows, map[string]any{"message": lines[i%len(lines)], "level": map[string]string{"state": "absent"}})
	}
	data := map[string]any{"state": "present", "value": rows}
	if family == "firewall" {
		data = map[string]any{"backend": "never_to_be_seen", "ruleset_digest": nil, "rules": map[string]string{"state": "unavailable", "reason": "tool_missing", "tool": "never-to-be-seen"}}
	}
	out, _ := json.Marshal(map[string]any{family: map[string]any{"schema_version": 1, "data": data}})
	return string(out)
}

func main() {
	version := flag.Bool("version", false, "")
	probeMode := flag.Bool("probe", false, "")
	inventory := flag.String("inventory", "", "")
	config := flag.String("config", "", "")
	format := flag.String("format", "json", "")
	withContent := flag.Bool("forensic", false, "")
	addr := flag.String("http", "", "")
	flag.Parse()
	switch {
	case *version:
		fmt.Println("stand-in 0.0.0")
	case *probeMode && *format == "text":
		fmt.Println("stand-in, for a person to read")
	case *probeMode:
		// Long enough to be seen by the sampler.
		time.Sleep(1500 * time.Millisecond)
		fmt.Fprintln(os.Stderr, "stand-in: a warning on stderr")
		fmt.Print(probe())
	case *withContent:
		fmt.Fprintln(os.Stderr, "never-to-be-seen")
		fmt.Println(forensic(*inventory))
	case *inventory != "":
		fmt.Printf(`{"standin": true, "inventory": %q}`+"\n", *inventory)
	default:
		if _, err := os.ReadFile(*config); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		http.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) { fmt.Fprintln(w, `{"status":"ok"}`) })
		// The status a daemon may really answer, with a body as long as a real
		// document, on one line: the recording must keep all of it.
		http.HandleFunc("GET /probe", func(w http.ResponseWriter, _ *http.Request) {
			http.Error(w, "stand-in: no probe "+strings.Repeat("0123456789", 45000)+" end of body", 500)
		})
		go func() {
			fmt.Fprintln(os.Stderr, http.ListenAndServe(*addr, nil))
			os.Exit(1)
		}()
		// The shape of a token: the recording must not keep it.
		fmt.Println("stand-in: listening, ghs_" + "0123456789abcdefABCDEF")
		stop := make(chan os.Signal, 1)
		signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
		<-stop
	}
}
