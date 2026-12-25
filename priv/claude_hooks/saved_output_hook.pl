#!/usr/bin/perl
# Symphony's Claude Code `PostToolBatch` hook: it gives the agent a copy it may read of each output
# Claude Code found too long to show. Claude Code saves such an output in the session's own folder
# (<config>/projects/<project>/<session id>/tool-results) and tells the agent to read it there, where a
# session on the operator's machine reads nothing: the same folder holds every other session's history.
# The rules that deny it stay whole; the hook, which runs outside them, copies this session's saved
# outputs, and nothing else, to `tool-results` beside this script, and tells the agent where each copy is.
#
# Claude Code passes the event as JSON on stdin after each round of tool calls, whatever the tool, once
# the outputs are saved. The hook always exits 0: with no copy, the agent has what it had without it.
use strict;
use warnings;
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_NOFOLLOW);
use File::Basename qw(basename dirname);
use File::Copy qw(copy);
use JSON::PP;

my $input = do { local $/; <STDIN> };
my $event = eval { JSON::PP->new->decode($input) };
exit 0 unless ref $event eq 'HASH';
my ($session, $transcript) = @{$event}{qw(session_id transcript_path)};
exit 0 unless defined $session && $session =~ /\A[A-Za-z0-9_-]+\z/;
# The session's folder has its transcript's name: any other path is not this session's.
exit 0 unless defined $transcript && basename($transcript) eq "$session.jsonl";
my $saved = dirname($transcript) . "/$session/tool-results";
exit 0 if -l $saved || !-d $saved;

my $copies = dirname($0) . "/tool-results";
mkdir $copies, 0700;
exit 0 if -l $copies || !-d $copies;

opendir my $folder, $saved or exit 0;
my @told;
for my $name (sort readdir $folder) {
  my ($from, $to) = ("$saved/$name", "$copies/$name");
  # A file of its own only, never one a link names, and each once.
  next if -l $from || !-f $from || -e $to || -l $to;
  sysopen my $source, $from, O_RDONLY | O_NOFOLLOW or next;
  sysopen my $target, $to, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600 or next;
  if (copy($source, $target) && close $target) { push @told, "$from: read $to" }
  else { unlink $to }
}
exit 0 unless @told;

my $words = "This session cannot open the folder Claude Code saves long outputs in. "
  . "Each has a copy your file tools and your shell can read:\n" . join "\n", @told;
print JSON::PP->new->ascii->encode({ hookSpecificOutput => { hookEventName => "PostToolBatch", additionalContext => $words } });
