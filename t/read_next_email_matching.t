#!/usr/bin/perl

# read_next_email_matching() must return the same emails, with the same
# number, line number, offset and length, as reading every email with
# read_next_email() and keeping the ones the pattern matches. Small read
# chunks make the buffer shift often while a match is remembered.

use strict;
use warnings;

use Test::More;
use File::Temp qw(tempfile);
use lib 't';
use Test::Utils;
use FileHandle;
use Mail::Mbox::MessageParser;

eval 'require Storable;';

if (defined $Storable::VERSION)
{
  my (undef, $cache_file) = tempfile();
  Mail::Mbox::MessageParser::SETUP_CACHE({'file_name' => $cache_file});
}

my @files = grep { $_ ne 't/mailboxes/vm-emacs.txt' } <t/mailboxes/*.txt>;

my @patterns = (
  # No email
  'zzzz no such text zzzz',
  # Some emails, in headers and bodies
  '^Subject:.*[Bb]oard',
  'motor',
  qr/^From: .*\@/m,
  # Every email
  '^From ',
  # Matches that span lines
  'the\s+handy',
);

my @chunk_sizes = (undef, 1000, 200);

plan tests => 4 * @files * @patterns * @chunk_sizes + 2 * @files +
  @files * (defined $Storable::VERSION ? 2 : 0);

my $default_chunk_size = $Mail::Mbox::MessageParser::Config{'read_chunk_size'};

foreach my $filename (@files)
{
  foreach my $chunk_size (@chunk_sizes)
  {
    local $Mail::Mbox::MessageParser::Config{'read_chunk_size'} =
      defined $chunk_size ? $chunk_size : $default_chunk_size;

    my $all = Read_All($filename);

    foreach my $pattern (@patterns)
    {
      my $regex = ref $pattern ? $pattern : qr/$pattern/m;
      my @expected = grep { $_->[4] =~ $regex } @$all;

      my $name = sprintf "%s, %s, chunk size %s", $filename, $pattern,
        defined $chunk_size ? $chunk_size : 'default';

      my $matching = Read_Matching($filename, $pattern);
      is_deeply($matching, \@expected, $name);

      # Same answers from the reader that every implementation falls back on
      my $generic = Read_Matching($filename, $pattern, 1);
      is_deeply($generic, \@expected, "$name, generic version");
    }
  }

  # Mixing calls, and changing the pattern, must give the emails that
  # stepping through the list of all emails gives. With the cache, the
  # cache implementation is used once the first reader has filled it.
  foreach my $enable_cache (0, defined $Storable::VERSION ? (1, 1) : ())
  {
  my $all = Read_All($filename);
  my @mixed_patterns = ('^Subject:.*[Bb]oard', 'motor', '^From ');
  my $reader = Make_Reader($filename, $enable_cache);
  my (@got, @expected);
  my $next = 0;
  for (my $call = 0; !$reader->end_of_file(); $call++)
  {
    if ($call % 4 == 3)
    {
      push @got, Describe($reader, $reader->read_next_email());
      push @expected, $all->[$next++];
    }
    else
    {
      my $pattern = $mixed_patterns[$call % 4];
      my $email = $reader->read_next_email_matching($pattern);
      push @got, Describe($reader, $email) if defined $email;
      $next++ while $next < @$all && $all->[$next][4] !~ /$pattern/m;
      push @expected, $all->[$next++] if $next < @$all;
    }
  }
  is_deeply(\@got, \@expected,
    "$filename, mixed calls, " . ref($reader));
  $reader->{'file_handle'}->close();
  }
}

# Using the cache: once it is filled, the cache implementation reads blocks of
# emails using the email boundaries it has stored
SKIP:
{
  skip('Storable not installed', 2 * @files * @patterns * @chunk_sizes)
    unless defined $Storable::VERSION;

  foreach my $filename (@files)
  {
    foreach my $chunk_size (@chunk_sizes)
    {
      local $Mail::Mbox::MessageParser::Config{'read_chunk_size'} =
        defined $chunk_size ? $chunk_size : $default_chunk_size;

      my $all = Read_All($filename);

      # Fill the cache
      Read_All($filename, 1);

      foreach my $pattern (@patterns)
      {
        my $regex = ref $pattern ? $pattern : qr/$pattern/m;
        my @expected = grep { $_->[4] =~ $regex } @$all;

        my $name = sprintf "cache, %s, %s, chunk size %s", $filename,
          $pattern, defined $chunk_size ? $chunk_size : 'default';

        my $reader = Make_Reader($filename, 1);
        is(ref $reader, 'Mail::Mbox::MessageParser::Cache',
          "$name, uses the cache");

        my @got;
        while (defined(my $email = $reader->read_next_email_matching($pattern)))
        {
          push @got, Describe($reader, $email);
        }
        $reader->{'file_handle'}->close();

        is_deeply(\@got, \@expected, $name);
      }
    }
  }
}

# Filling the cache while skipping emails must store what reading every email
# stores
SKIP:
{
  skip('Storable not installed', scalar @files)
    unless defined $Storable::VERSION;

  foreach my $filename (@files)
  {
    local $Mail::Mbox::MessageParser::Config{'read_chunk_size'} = 1000;

    delete $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$filename};
    Read_All($filename, 1);
    my $expected = Cached_Emails($filename);

    delete $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$filename};
    my $reader = Make_Reader($filename, 1);
    1 while defined $reader->read_next_email_matching('^Subject:.*[Bb]oard');
    $reader->{'file_handle'}->close();

    is_deeply(Cached_Emails($filename), $expected,
      "$filename, cache filled while skipping");
  }
}

# ---------------------------------------------------------------------------

sub Make_Reader
{
  my $filename = shift;
  my $enable_cache = shift || 0;

  my $reader = Mail::Mbox::MessageParser->new({
    'file_name'    => $filename,
    'file_handle'  => FileHandle->new($filename),
    'enable_cache' => $enable_cache,
    'enable_grep'  => 0,
    'force_processing' => 1,
  });
  die $reader unless ref $reader;

  return $reader;
}

sub Cached_Emails
{
  my $filename = shift;

  return [ map { { %$_ } }
    @{ $Mail::Mbox::MessageParser::MetaInfo::_CACHE->{$filename}{'emails'} } ];
}

sub Describe
{
  my ($reader, $email) = @_;

  return [ $reader->number(), $reader->line_number(), $reader->offset(),
    $reader->length(), $$email ];
}

sub Read_All
{
  my $filename = shift;
  my $enable_cache = shift;

  my $reader = Make_Reader($filename, $enable_cache);
  my @emails;
  until ($reader->end_of_file())
  {
    my $email = $reader->read_next_email();
    push @emails, Describe($reader, $email);
  }
  $reader->{'file_handle'}->close();

  return \@emails;
}

sub Read_Matching
{
  my ($filename, $pattern, $generic) = @_;

  my $reader = Make_Reader($filename);
  my @emails;
  while (1)
  {
    my $email = $generic
      ? Mail::Mbox::MessageParser::read_next_email_matching($reader, $pattern)
      : $reader->read_next_email_matching($pattern);
    last unless defined $email;
    push @emails, Describe($reader, $email);
  }
  $reader->{'file_handle'}->close();

  return \@emails;
}
