# src/state/journal.nu
# Yggdrasil configuration manager — roll-forward transaction journal (RFC-043, ADR-01)

export use ../types.nu APPLY_STEPS
use ../types.nu PendingJournal
use paths.nu [ensure-ygg-dirs, fs-windows]
use io.nu [atomic-save]
use lock.nu [check-process-alive]

# Coerce a PID read from a journal file to int; anything unparsable becomes 0 (dead)
def coerce-pid [value: any]: nothing -> int {
    try { $value | into int } catch { 0 }
}

# Determine the failing/incomplete step in canonical APPLY_STEPS order
def find-failed-step [steps: record]: nothing -> string {
    let cols = ($steps | columns)
    let order = ($APPLY_STEPS | where { |k| $k in $cols } | append ($cols | where { |k| $k not-in $APPLY_STEPS }))
    for k in $order {
        let st = ($steps | get -o $k | default "PENDING")
        if $st in ["IN_PROGRESS", "FAILED"] {
            return $k
        }
    }
    for k in $order {
        let st = ($steps | get -o $k | default "PENDING")
        if $st != "COMMITTED" {
            return $k
        }
    }
    ""
}

# Begin transaction journal in $YGG_HOME/.state/journal.json (RFC-043).
# Steps listed in --idle-steps have no work and are recorded as COMMITTED right away.
export def begin-journal-transaction [
    ygg_home: string,
    plan: record,
    command: string = "apply",
    --idle-steps: list<string> = []
]: nothing -> string {
    ensure-ygg-dirs $ygg_home
    let state_dir = ($ygg_home | path join ".state")
    # Snapshot pre-transaction state.json.bak once before any mutation (ADR-01).
    let state_file = ($state_dir | path join "state.json")
    if (($state_file | path type) == "file") {
        cp -f $state_file ($state_dir | path join "state.json.bak")
    }
    let journal_file = ($state_dir | path join "journal.json")
    let plan_str = ($plan | to json)
    let plan_hash = ($plan_str | hash sha256)
    let steps = ($APPLY_STEPS | reduce -f {} { |k, acc| $acc | insert $k (if $k in $idle_steps { "COMMITTED" } else { "PENDING" }) })
    let payload = {
        version: 2,
        pid: $nu.pid,
        command: $command,
        started: (date now | date to-timezone utc | format date "%Y-%m-%dT%H:%M:%SZ"),
        plan_hash: $plan_hash,
        status: "in_progress",
        failed_step: "",
        error: "",
        steps: $steps
    }
    atomic-save $journal_file ($payload | to json --indent 2) --private
    $journal_file
}

# Atomically update step status in transaction journal (RFC-043).
# Does not invoke restrict-file-access on step transitions to avoid 2x icacls spawns per step on Windows (ADR-04).
export def record-journal-step [ygg_home: string, step_name: string, status: string]: nothing -> nothing {
    let state_dir = ($ygg_home | path join ".state")
    let journal_file = ($state_dir | path join "journal.json")
    if not ($journal_file | path exists) {
        return
    }
    let loaded = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { {} }
    } catch { {} })
    let steps = ($loaded.steps? | default {})
    let updated_steps = ($steps | upsert $step_name $status)
    let updated_payload = ($loaded | upsert steps $updated_steps)
    let serialized = ($updated_payload | to json --indent 2)
    if (fs-windows) and ($journal_file | path exists) {
        # Write in-place to preserve the restricted DACL created by begin-journal-transaction with 0 icacls spawns (ADR-04).
        $serialized | save -f $journal_file
    } else {
        atomic-save $journal_file $serialized --private
    }
}

# Fail transaction journal by recording failure status, failed step, and error message (RFC-043)
export def fail-journal-transaction [ygg_home: string, error_msg: string]: nothing -> nothing {
    let state_dir = ($ygg_home | path join ".state")
    let journal_file = ($state_dir | path join "journal.json")
    if not ($journal_file | path exists) {
        return
    }
    let loaded = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { {} }
    } catch { {} })

    let steps = ($loaded.steps? | default {})
    let failed_step = (find-failed-step $steps)
    let updated_steps = if ($failed_step != "") {
        $steps | upsert $failed_step "FAILED"
    } else {
        $steps
    }

    let updated_payload = ($loaded
        | upsert status "failed"
        | upsert failed_step $failed_step
        | upsert error $error_msg
        | upsert steps $updated_steps
    )

    atomic-save $journal_file ($updated_payload | to json --indent 2) --private
}

# Commit transaction journal by removing $YGG_HOME/.state/journal.json (RFC-043)
export def commit-journal-transaction [ygg_home: string]: nothing -> nothing {
    let journal_file = ($ygg_home | path join ".state" "journal.json")
    if ($journal_file | path exists) {
        try { rm -f $journal_file } catch { }
    }
}

# Check for transaction journal state in $YGG_HOME/.state/journal.json (RFC-043)
# State enum: "none" (file absent), "active" (in_progress with live PID),
# "interrupted" (in_progress with dead PID, v1 format, unreadable), "failed" (failed status)
export def check-pending-journal [ygg_home: string]: nothing -> PendingJournal {
    let journal_file = ($ygg_home | path join ".state" "journal.json")
    if not ($journal_file | path exists) {
        return {
            state: "none",
            started: "",
            failed_step: "",
            error: "",
            plan_hash: "",
            steps: {}
        }
    }

    let data = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { null }
    } catch { null })

    if ($data == null) {
        return {
            state: "interrupted",
            started: "",
            failed_step: "",
            error: "unreadable journal",
            plan_hash: "",
            steps: {}
        }
    }

    let started = ($data.started? | default ($data.timestamp? | default ""))
    let plan_hash = ($data.plan_hash? | default "")
    let steps = ($data.steps? | default {})
    let error_text = ($data.error? | default "")
    let raw_failed_step = ($data.failed_step? | default "")
    let failed_step = if ($raw_failed_step != "") { $raw_failed_step } else { find-failed-step $steps }

    # v1 journal (missing version or not 2) is treated as interrupted
    if (($data.version? | default 0) != 2) {
        return {
            state: "interrupted",
            started: $started,
            failed_step: $failed_step,
            error: $error_text,
            plan_hash: $plan_hash,
            steps: $steps
        }
    }

    # Version 2
    let status = ($data.status? | default "")
    let state = if $status == "failed" {
        "failed"
    } else if $status == "in_progress" {
        let pid = (coerce-pid ($data.pid? | default 0))
        if (check-process-alive $pid) {
            "active"
        } else {
            "interrupted"
        }
    } else {
        "interrupted"
    }

    {
        state: $state,
        started: $started,
        failed_step: $failed_step,
        error: $error_text,
        plan_hash: $plan_hash,
        steps: $steps
    }
}
