#!/usr/bin/perl
# Symphony's Claude Code `PreToolUse` hook for the Bash tool: it answers a `gh` command with the tools
# that replace it. Which tools those are, among the ones the session has, Symphony writes in
# github-cli-tools.json beside this script: a sentence for each subcommand a tool replaces ("pr view"), and one for
# any other ("other"). The session's permission rules deny `gh` already, with a message that only says so;
# the hook runs before them and says what to use. It looks at the program of each simple command outside
# quotes, comments and heredocs, so a `gh` it does not see is still denied by the rules.
#
# Claude Code passes the tool call as JSON on stdin. Exit 2 refuses the command and shows stderr to
# the agent; anything else leaves the decision to the permission rules.
use strict;
use warnings;
use File::Basename qw(dirname);
use JSON::PP;

my $input = do { local $/; <STDIN> };
my $event = eval { JSON::PP->new->decode($input) };
exit 0 unless ref $event eq 'HASH' && ref $event->{tool_input} eq 'HASH';
my $command = $event->{tool_input}{command};
exit 0 unless defined $command && !ref $command;

$command =~ s/<<-?\s*\\?(['"]?)([\w-]+)\1(.*?)\n.*?^\s*\2\s*$/$3/gms;
# An escaped character, a quoted string or a comment, whichever comes first.
$command =~ s/\\.|'[^']*'|"(?:\\.|[^"\\])*"|(?<!\S)#[^\n]*/Q/gs;
# The flags gh takes before a subcommand as well as after it, each with its value.
my $flags = qr/(?:[ \t]+(?:(?:-R|--repo|--hostname)(?:[ \t]+|=)|-R)[^\s;&|()]+)*/;
my @subcommands;
push @subcommands, join " ", grep { defined } $1, $2
  while $command =~ /(?:^|[;&|\n]|(?<!=)\()\s*(?:\w+=\S*\s+)*(?:env\s+|command\s+|exec\s+)?ghe?(?=\s|$)$flags(?:[ \t]+([a-z][a-z-]*))?$flags(?:[ \t]+([a-z][a-z-]*))?/g;
exit 0 unless @subcommands;

my $tools = eval {
  open my $file, "<", dirname($0) . "/github-cli-tools.json" or die;
  local $/;
  JSON::PP->new->decode(<$file>);
} || { other => "Symphony's own `github_*` tools, in this session's tool list, read GitHub for this repository." };
my %said;
my @answers = grep { !$said{$_}++ } map { $tools->{$_} // $tools->{other} } @subcommands;
print STDERR "`gh` is not available in this session. @answers\n";
exit 2;
