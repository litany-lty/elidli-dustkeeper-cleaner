package forage

// ProjectGuards takes the same exclusions as the foreground workspace scanner.
// It grants no authority to move a file, and never initializes a repository.
func ProjectGuards(env *Env) ([]string, error) {
	e := *env
	if err := e.guardWithRecovery(false); err != nil {
		return nil, err
	}
	if e.choices.personalUnavailable {
		return nil, errWorkChanged
	}
	return append([]string{}, e.userAvoid...), nil
}
