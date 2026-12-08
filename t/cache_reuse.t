#!/usr/bin/perl

# Test that the cache is versioned, that it is reused when a mailbox is
# appended to, and that cached emails that don't match the mailbox are noticed.

use strict;
use warnings;

use Test::More;
use lib 't';
use Test::Utils;
use File::Temp;
use Mail::Mbox::MessageParser;
use Mail::Mbox::MessageParser::MetaInfo;

eval { require Storable; };

plan skip_all => 'Storable not installed' unless defined $Storable::VERSION;

plan tests => 68;

my $mailbox_filename = "$TEMPDIR/cache_reuse_mailbox";
my (undef, $cache_filename) = File::Temp::tempfile(UNLINK => 1);

Mail::Mbox::MessageParser::SETUP_CACHE({'file_name' => $cache_filename});

foreach my $source_filename ('t/mailboxes/mailarc-1.txt', 't/mailboxes/mailarc-1-dos.txt')
{
  print "Testing $source_filename\n";

  TestMailbox($source_filename);
}

# ---------------------------------------------------------------------------

sub TestMailbox
{
  my $source_filename = shift;

  my $mail = read_binary($source_filename);

  # Split the mailbox before its last email
  my ($nl) = $mail =~ /(\r?\n)/;
  my ($first_part, $second_part) = $mail =~ /\A(.*$nl$nl)(From .*)\z/s;
  die "Couldn't split $source_filename" unless defined $second_part;

  my $expected = Parse($source_filename, 0);

  # ---------------------------------------------------------------------------

  {
    write_binary($mailbox_filename, $mail);

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'First read fills the cache');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Second read uses the cache');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Cached emails are right');
  }

  # ---------------------------------------------------------------------------

  {
    # A cache made by another version is ignored
    my $data = Storable::retrieve($cache_filename);
    $data->{'module_version'} = '0.01';
    Storable::store($data, $cache_filename);

    ReloadCache();

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Cache from another version is ignored');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Emails are right');

    # So is a cache in the old format, which had no version
    Mail::Mbox::MessageParser::MetaInfo::WRITE_CACHE();
    Storable::store({ $mailbox_filename => { 'size' => 0 } }, $cache_filename);

    $Mail::Mbox::MessageParser::MetaInfo::_CACHE = {};
    Mail::Mbox::MessageParser::SETUP_CACHE({'file_name' => $cache_filename});

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Cache without a version is ignored');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'New cache is used');
  }

  # ---------------------------------------------------------------------------

  {
    # Appending to the mailbox keeps the cached emails
    write_binary($mailbox_filename, $first_part);
    Parse($mailbox_filename, 1);
    ReloadCache();

    AppendToMailbox($second_part);

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Appended mailbox uses the cache');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Emails of the appended mailbox are right');
    is($Mail::Mbox::MessageParser::MetaInfo::UPDATING_CACHE, 0, 'Cache is complete');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Cache covers the new emails');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Emails from the updated cache are right');
    is($result->{'switched'}, 0, 'Cache covers the whole mailbox');
  }

  # ---------------------------------------------------------------------------

  {
    # Appending something that doesn't start with an email (the last email
    # grows) means that the mailbox is parsed again
    write_binary($mailbox_filename, $first_part);
    Parse($mailbox_filename, 1);
    ReloadCache();

    AppendToMailbox("More text for the last email$nl$nl$second_part");

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Mailbox that grew otherwise is parsed again');
    is_deeply($result->{'emails'}, Parse($mailbox_filename, 0)->{'emails'}, 'Emails are right');
  }

  # ---------------------------------------------------------------------------

  {
    # The last line of the mailbox must be blank, or the Perl implementation
    # would not split the email there
    my $no_blank_line = $first_part;
    $no_blank_line =~ s/$nl$nl\z/$nl/;

    write_binary($mailbox_filename, $no_blank_line);
    Parse($mailbox_filename, 1);
    ReloadCache();

    AppendToMailbox($second_part);

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'No blank line before the new email: parsed again');
    is_deeply($result->{'emails'}, Parse($mailbox_filename, 0)->{'emails'}, 'Emails are right');
  }

  # ---------------------------------------------------------------------------

  {
    # A change near the end of the cached emails means that the mailbox is
    # parsed again
    write_binary($mailbox_filename, $first_part);
    Parse($mailbox_filename, 1);
    ReloadCache();

    my $changed = $first_part;
    substr($changed, -20, 1) = substr($changed, -20, 1) eq 'x' ? 'y' : 'x';
    write_binary($mailbox_filename, $changed . $second_part);

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Changed end of mailbox: parsed again');
    is_deeply($result->{'emails'}, Parse($mailbox_filename, 0)->{'emails'}, 'Emails are right');
  }

  # ---------------------------------------------------------------------------

  {
    # A cached email that doesn't end where the next email starts is noticed,
    # and the Perl implementation takes over
    write_binary($mailbox_filename, $mail);
    Parse($mailbox_filename, 1);
    ReloadCache();

    $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$mailbox_filename}{'emails'}[2]{'length'}++;

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Bad cache entry: starts with the cache');
    is($result->{'switched'}, 1, 'Bad cache entry: switches to Perl');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Bad cache entry: emails are right');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Bad cache entry was thrown away');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Cache was made again');
    is($result->{'switched'}, 0, 'New cache is right');
  }

  # ---------------------------------------------------------------------------

  {
    # Same for the last email, which must end at the end of the mailbox
    $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$mailbox_filename}{'emails'}[-1]{'length'}--;

    my $result = Parse($mailbox_filename, 1);
    is($result->{'switched'}, 1, 'Short last email: switches to Perl');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Short last email: emails are right');
  }

  # ---------------------------------------------------------------------------

  {
    # A prologue of the wrong length is noticed before anything is returned, and
    # the mailbox is parsed again
    write_binary($mailbox_filename, $mail);
    Parse($mailbox_filename, 1);
    ReloadCache();

    $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$mailbox_filename}{'emails'}[0]{'offset'} += 3;

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Perl', 'Bad prologue length: parsed again');
    is_deeply($result->{'emails'}, $expected->{'emails'}, 'Bad prologue length: emails are right');
    is($result->{'prologue'}, $expected->{'prologue'}, 'Bad prologue length: prologue is right');

    ReloadCache();

    $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Bad prologue length: cache was made again');
    is($result->{'switched'}, 0, 'Bad prologue length: new cache is right');
  }

  # ---------------------------------------------------------------------------

  {
    # A mailbox can be appended to more than once
    write_binary($mailbox_filename, $first_part);
    Parse($mailbox_filename, 1);
    ReloadCache();

    # The mailbox must end with a blank line for the next email to start
    AppendToMailbox("$second_part$nl");
    Parse($mailbox_filename, 1);
    ReloadCache();

    AppendToMailbox($second_part);

    my $result = Parse($mailbox_filename, 1);
    is($result->{'implementation'}, 'Cache', 'Appended twice: uses the cache');
    is_deeply($result->{'emails'}, Parse($mailbox_filename, 0)->{'emails'}, 'Appended twice: emails are right');
  }
}

# ---------------------------------------------------------------------------

# Writes the cache, and reads it back as a new run would
sub ReloadCache
{
  Mail::Mbox::MessageParser::MetaInfo::WRITE_CACHE();
  $Mail::Mbox::MessageParser::MetaInfo::_CACHE = {};
  Mail::Mbox::MessageParser::SETUP_CACHE({'file_name' => $cache_filename});
}

# ---------------------------------------------------------------------------

sub AppendToMailbox
{
  my $text = shift;

  write_binary($mailbox_filename, read_binary($mailbox_filename) . $text);
}

# ---------------------------------------------------------------------------

# Reads the whole mailbox. Returns the implementation that was chosen, whether
# it switched to another one, the prologue, and each email with its number,
# line number, offset and length.
sub Parse
{
  my $filename = shift;
  my $enable_cache = shift;

  my $folder_reader = Mail::Mbox::MessageParser->new({
    'file_name' => $filename,
    'enable_cache' => $enable_cache,
    'enable_grep' => 0,
  });

  die $folder_reader unless ref $folder_reader;

  my ($implementation) = ref($folder_reader) =~ /(\w+)$/;

  my @emails;

  while (!$folder_reader->end_of_file())
  {
    my $email = $folder_reader->read_next_email();

    push @emails, [ $folder_reader->number, $folder_reader->line_number,
      $folder_reader->offset, $folder_reader->length, $$email ];
  }

  my ($final_implementation) = ref($folder_reader) =~ /(\w+)$/;

  return {
    'implementation' => $implementation,
    'switched' => $final_implementation eq $implementation ? 0 : 1,
    'prologue' => $folder_reader->prologue,
    'emails' => \@emails,
  };
}
