#!/usr/bin/perl
# Symphony's Claude Code `PreToolUse` hook for the Bash tool: it answers a `gh` command with the tools
# that replace it. The session's permission rules deny `gh` already, with a message that only says so;
# the hook runs before them and says what to use. It looks at the program of each simple command outside
# quotes, comments and heredocs, so a `gh` it does not see is still denied by the rules.
#
# Claude Code passes the tool call as JSON on stdin. Exit 2 refuses the command and shows stderr to
# the agent; anything else leaves the decision to the permission rules.
use strict;
use warnings;
use JSON::PP;

my $input = do { local $/; <STDIN> };
my $event = eval { JSON::PP->new->decode($input) };
exit 0 unless ref $event eq 'HASH' && ref $event->{tool_input} eq 'HASH';
my $command = $event->{tool_input}{command};
exit 0 unless defined $command && !ref $command;

$command =~ s/<<-?\s*\\?(['"]?)([\w-]+)\1(.*?)\n.*?^\s*\2\s*$/$3/gms;
# An escaped character, a quoted string or a comment, whichever comes first.
$command =~ s/\\.|'[^']*'|"(?:\\.|[^"\\])*"|(?<!\S)#[^\n]*/Q/gs;
exit 0 unless $command =~ /(?:^|[;&|\n]|(?<!=)\()\s*(?:\w+=\S*\s+)*(?:env\s+|command\s+|exec\s+)?ghe?(?=\s|$)/;

print STDERR "`gh` is not available in this session. Symphony's own tools read GitHub for this repository: "
  . "`github_ci_runs` lists workflow runs on any branch and reads a run's attempts and artifacts, and "
  . "`github_ci_log` reads a failed job's log. The other `github_*` tools this session has are in its tool list.\n";
exit 2;
