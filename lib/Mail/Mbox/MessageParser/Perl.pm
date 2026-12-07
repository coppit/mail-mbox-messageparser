package Mail::Mbox::MessageParser::Perl;

use 5.008001;
use strict;
use warnings;
use Carp;

use Mail::Mbox::MessageParser;
use Mail::Mbox::MessageParser::Config;

our $VERSION = '1.6006';
our ($_DEBUG, @ISA);

@ISA = qw( Exporter Mail::Mbox::MessageParser );

*_DEBUG = \$Mail::Mbox::MessageParser::_DEBUG;
*_dprint = \&Mail::Mbox::MessageParser::_dprint;
sub _dprint;

# Returns the compiled pattern for a regex source, compiling it the first
# time only for efficiency. The cache is keyed by source, so each line ending
# gets its own pattern, and a changed from_pattern in the config is compiled
# anew.
{
  my %compiled_patterns;

  sub _compiled_pattern
  {
    my $source = shift;
    return $compiled_patterns{$source} ||= qr/$source/m;
  }
}

#-------------------------------------------------------------------------------

sub new
{
  my ($proto, $self) = @_;

  carp "Need file_handle option" unless defined $self->{'file_handle'};

  bless ($self, __PACKAGE__);

  $self->_init();

  return $self;
}

#-------------------------------------------------------------------------------

sub _init
{
  my $self = shift;

  $self->{'CURRENT_LINE_NUMBER'} = 1;
  $self->{'CURRENT_OFFSET'} = 0;

  $self->{'READ_BUFFER'} = '';
  $self->{'START_OF_EMAIL'} = 0;
  $self->{'END_OF_EMAIL'} = 0;

  $self->{'MATCH_RATE'} = 0;

  $self->{'READ_CHUNK_SIZE'} =
    $Mail::Mbox::MessageParser::Config{'read_chunk_size'};

  $self->SUPER::_init();
}

#-------------------------------------------------------------------------------

sub reset
{
  my $self = shift;

  $self->{'CURRENT_LINE_NUMBER'} = ($self->{'prologue'} =~ tr/\n//) + 1;
  $self->{'CURRENT_OFFSET'} = length($self->{'prologue'});

  $self->{'READ_BUFFER'} = '';
  $self->{'START_OF_EMAIL'} = 0;
  $self->{'END_OF_EMAIL'} = 0;

  delete $self->{'SEARCH'};
  $self->{'MATCH_RATE'} = 0;

  $self->SUPER::reset();
}

#-------------------------------------------------------------------------------

sub end_of_file
{
  my $self = shift;

  # Reset eof in case the file was appended to. Hopefully this works all the
  # time. See perldoc -f seek for details.
  seek($self->{'file_handle'},0,1) if eof $self->{'file_handle'};

  return eof $self->{'file_handle'} &&
    $self->{'END_OF_EMAIL'} == length($self->{'READ_BUFFER'});
}

#-------------------------------------------------------------------------------

sub _read_prologue
{
  my $self = shift;

  _dprint "Reading mailbox prologue using Perl";

  $self->_read_until_match(
    _compiled_pattern($Mail::Mbox::MessageParser::Config{'from_pattern'}),0);

  my $start_of_email = pos($self->{'READ_BUFFER'});
  $self->{'prologue'} = substr($self->{'READ_BUFFER'}, 0, $start_of_email);

  # Set up for read_next_email
  $self->{'CURRENT_LINE_NUMBER'} += ($self->{'prologue'} =~ tr/\n//);
  $self->{'CURRENT_OFFSET'} = $start_of_email;
  $self->{'END_OF_EMAIL'} = $start_of_email;
}

#-------------------------------------------------------------------------------

sub read_next_email
{
  my $self = shift;

  return undef if $self->end_of_file(); ## no critic (ProhibitExplicitReturnUndef)

  $self->_find_next_email();

  return $self->_extract_email_and_finalize();
}

#-------------------------------------------------------------------------------

sub read_next_email_matching
{
  my $self = shift;
  my $pattern = shift;

  $pattern = _compiled_pattern($pattern) unless ref $pattern eq 'Regexp';

  until ($self->end_of_file())
  {
    # Searching ahead pays off when it skips emails. Where most emails match,
    # it can't skip any and only adds work, so then read and match each email
    # as read_next_email() does. MATCH_RATE follows the share of recent emails
    # that matched.
    if ($self->{'MATCH_RATE'} >= 0.25)
    {
      $self->_find_next_email();
      my $email = $self->_extract_email_and_finalize();
      my $matched = $$email =~ $pattern ? 1 : 0;
      $self->{'MATCH_RATE'} = 0.9 * $self->{'MATCH_RATE'} + 0.1 * $matched;
      return $email if $matched;
      next;
    }

    my $email_number = $self->{'email_number'};

    # This never reaches the end of the file: it stops at the start of an
    # email
    $self->_skip_emails_before_match($pattern);

    $self->{'MATCH_RATE'} *= 0.9 ** ($self->{'email_number'} - $email_number)
      if $self->{'email_number'} != $email_number;

    $self->_find_next_email();

    my $email_end = $self->{'CURRENT_OFFSET'} - $self->{'START_OF_EMAIL'} +
      $self->{'END_OF_EMAIL'};

    # Usually the skip already found the next match
    my $search = $self->{'SEARCH'};
    my $match;
    $match = $search->{'match'}
      if defined $search && $search->{'pattern'} eq $pattern;
    $match = $self->_next_match($pattern, $self->{'START_OF_EMAIL'})
      unless defined $match && $match >= $self->{'CURRENT_OFFSET'};

    if (defined $match && $match < $email_end)
    {
      $self->{'MATCH_RATE'} = 0.9 * $self->{'MATCH_RATE'} + 0.1;

      my $email = $self->_extract_email_and_finalize();

      # A match that ends in the email doesn't need checking again
      return $email if $self->{'SEARCH'}{'match_end'} <= $email_end ||
        $$email =~ $pattern;
    }
    else
    {
      $self->{'MATCH_RATE'} *= 0.9;
      $self->_skip_email_and_finalize();
    }
  }

  return undef; ## no critic (ProhibitExplicitReturnUndef)
}

#-------------------------------------------------------------------------------

# Returns the mailbox offset of the first match of the pattern at or after
# buffer position $from, or undef if there is none in the buffer. The pattern
# is searched for in the whole buffer, not one email at a time, and the result
# is remembered, so the emails before a match are skipped without searching
# them again. Offsets in the mailbox are kept, not positions in the buffer,
# because the buffer is shifted as it is read.
sub _next_match
{
  my $self = shift;
  my $pattern = shift;
  my $from = shift;

  # The mailbox offset of the start of the buffer
  my $buffer_offset = $self->{'CURRENT_OFFSET'} - $self->{'START_OF_EMAIL'};
  my $from_offset = $buffer_offset + $from;
  my $buffer_end = $buffer_offset + length($self->{'READ_BUFFER'});

  my $search = $self->{'SEARCH'};

  if (defined $search && $search->{'pattern'} eq $pattern &&
      $search->{'from'} <= $from_offset)
  {
    # The first match after where the last search started
    if (defined $search->{'match'})
    {
      return $search->{'match'} if $search->{'match'} >= $from_offset;
    }
    # The last search found no match up to the end of the buffer then
    elsif ($search->{'to'} >= $buffer_end)
    {
      return undef; ## no critic (ProhibitExplicitReturnUndef)
    }
  }

  $search = $self->{'SEARCH'} ||= {};
  $search->{'pattern'} = $pattern;
  $search->{'from'} = $from_offset;
  $search->{'to'} = $buffer_end;
  $search->{'match'} = undef;

  # Searching must not disturb the parser's position in the buffer
  my $saved_position = pos($self->{'READ_BUFFER'});

  pos($self->{'READ_BUFFER'}) = $from;
  if ($self->{'READ_BUFFER'} =~ m/$pattern/g)
  {
    $search->{'match'} = $buffer_offset + $-[0];
    $search->{'match_end'} = $buffer_offset + $+[0];
  }

  pos($self->{'READ_BUFFER'}) = $saved_position;

  return $search->{'match'};
}

#-------------------------------------------------------------------------------

# Steps over the emails in the buffer that end before the next match of the
# pattern, without copying them. It stops at any email it can't be sure about,
# such as a multipart email or one that ends after the buffer, and leaves that
# to _find_next_email(). The boundaries it finds are the ones
# _find_next_email() would find.
sub _skip_emails_before_match
{
  my $self = shift;
  my $pattern = shift;

  my $buffer = \$self->{'READ_BUFFER'};
  my $first_start = $self->{'END_OF_EMAIL'};

  # Between emails, CURRENT_OFFSET is the offset of the next email, so make
  # START_OF_EMAIL its position in the buffer, as _find_next_email() would
  $self->{'START_OF_EMAIL'} = $first_start;

  my $match = $self->_next_match($pattern, $first_start);
  my $buffer_offset = $self->{'CURRENT_OFFSET'} - $self->{'START_OF_EMAIL'};
  my $limit = defined $match ? $match - $buffer_offset : length($$buffer);

  my $endline = $self->{'endline'};
  my $blank_line = $endline x 2;
  my $from_pattern =
    _compiled_pattern($Mail::Mbox::MessageParser::Config{'from_pattern'});

  my $start = $first_start;
  my $resume_position = pos($$buffer);
  my $count = 0;

  # Lines in the emails skipped so far, counted only when filling the cache
  my $lines = 0;

  # The position of the next multipart Content-Type line, so each header
  # doesn't have to be searched for one
  my $multipart = -1;

  while (1)
  {
    # Where _read_header() would start looking for the end of the header
    my $search_start = $resume_position;
    $search_start = $start
      if !defined $search_start || $search_start < $start;

    my $end_of_header = index($$buffer, $blank_line, $search_start);
    last if $end_of_header == -1 || $end_of_header >= $limit;

    # Leave multipart emails to _find_next_email()
    if ($multipart < $start)
    {
      pos($$buffer) = $start;
      $multipart = $$buffer =~ /^content-type: *multipart/img ? $-[0] :
        length($$buffer);
    }
    last if $multipart < $end_of_header;

    # Look for the next email as _read_rest_of_email() does
    pos($$buffer) = $end_of_header;

    my $end;
    while ($$buffer =~ m/$from_pattern/g)
    {
      my $candidate = pos($$buffer) - length($1);

      if (_STARTS_EMAIL($buffer, $start, $candidate, $endline))
      {
        $end = $candidate;
        last;
      }
    }

    last unless defined $end && $end <= $limit;

    # Record the email in the cache as read_next_email() would
    if ($Mail::Mbox::MessageParser::UPDATING_CACHE)
    {
      my $emails = $Mail::Mbox::MessageParser::Cache::_CACHE->
        {$self->{'file_name'}}{'emails'};

      $emails->[$self->{'email_number'} + $count] = {
        'length' => $end - $start,
        'line_number' => $self->{'CURRENT_LINE_NUMBER'} + $lines,
        'offset' => $self->{'CURRENT_OFFSET'} + $start - $first_start,
        'validated' => 1,
      };

      $Mail::Mbox::MessageParser::Cache::_CACHE->
        {$self->{'file_name'}}{'modified'} = 1;

      $lines += (substr($$buffer, $start, $end - $start) =~ tr/\n//);
    }

    $count++;
    $start = $end;
    $resume_position = pos($$buffer);
  }

  pos($$buffer) = $resume_position;

  return unless $count;

  $self->{'CURRENT_LINE_NUMBER'} +=
    (substr($$buffer, $first_start, $start - $first_start) =~ tr/\n//);
  $self->{'CURRENT_OFFSET'} += $start - $first_start;
  $self->{'email_number'} += $count;
  $self->{'START_OF_EMAIL'} = $self->{'END_OF_EMAIL'} = $start;

  return;
}

#-------------------------------------------------------------------------------

# Finds the start and end of the next email in the buffer, reading more of the
# mailbox as needed.
sub _find_next_email
{
  my $self = shift;

  $self->{'email_line_number'} = $self->{'CURRENT_LINE_NUMBER'};
  $self->{'email_offset'} = $self->{'CURRENT_OFFSET'};

  $self->{'START_OF_EMAIL'} = $self->{'END_OF_EMAIL'};

  # Slurp in an entire multipart email (but continue looking for the next
  # header so that we can get any following newlines as well)
  unless ($self->_read_header())
  {
    return;
  }

  unless ($self->_read_email_parts())
  {
    # Could issue a warning here, but I'm not sure how to do this cleanly for
    # a work-only module like this. Maybe something like CGI's cgi_error()?
    _dprint "Inconsistent multi-part message. Could not find ending for " .
      "boundary \"" . $self->_multipart_boundary() . "\"";

    # Try to read the content length and use that
    my $email_header = substr($self->{'READ_BUFFER'}, $self->{'START_OF_EMAIL'},
      $self->{'START_OF_BODY'} - $self->{'START_OF_EMAIL'});

    my $content_length = Mail::Mbox::MessageParser::_GET_HEADER_FIELD(
      \$email_header, 'Content-Length:', $self->{'endline'});

    if (defined $content_length)
    {
      $content_length =~ s/Content-Length: *(\d+).*/$1/i;
      pos($self->{'READ_BUFFER'}) = $self->{'START_OF_EMAIL'} + $content_length;
    }
    # Otherwise use the start of the body 
    else
    {
      pos($self->{'READ_BUFFER'}) = $self->{'START_OF_BODY'};
    }

    # Reset the search and look for the start of the
    # next email.
    $self->_read_rest_of_email();

    return;
  }

  $self->_read_rest_of_email();

  return;
}

#-------------------------------------------------------------------------------

sub _read_rest_of_email
{
  my $self = shift;

  my $previous_backup;
  my $from_pattern =
    _compiled_pattern($Mail::Mbox::MessageParser::Config{'from_pattern'});

  # Look for the start of the next email
  while (1)
  {
    while ($self->{'READ_BUFFER'} =~ m/$from_pattern/g)
    {
      $self->{'END_OF_EMAIL'} = pos($self->{'READ_BUFFER'}) - length($1);

      next unless _STARTS_EMAIL(\$self->{'READ_BUFFER'},
        $self->{'START_OF_EMAIL'}, $self->{'END_OF_EMAIL'}, $self->{'endline'});

      # Found the next email!
      return;
    }

    # Didn't find next email in current buffer. Most likely we need to read some
    # more of the mailbox. Shift the current email to the front of the buffer
    # unless we've already done so.
    my $shift_amount = $self->{'START_OF_EMAIL'};
    $self->{'READ_BUFFER'} =
      substr($self->{'READ_BUFFER'}, $self->{'START_OF_EMAIL'});
    $self->{'START_OF_EMAIL'} -= $shift_amount;
    $self->{'START_OF_BODY'} -= $shift_amount;
    pos($self->{'READ_BUFFER'}) = length($self->{'READ_BUFFER'});

    # Start looking at the end of the buffer, but back up some in case the
    # edge of the newly read buffer contains the start of a new header. I
    # believe the RFC says header lines can be at most 90 characters long.
    my $backup_amount = 90;
    $backup_amount = length($self->{'READ_BUFFER'}) - 1
      if length($self->{'READ_BUFFER'}) < $backup_amount;

    # Avoid an infinite loop that can occur if the pattern is within the
    # 90-character lookback, but doesn't indicate the start of the next email.
    # We detect this case as one where we previously shifted the email to
    # the start of the buffer.
    if ($shift_amount == 0) {
      $previous_backup--;
      $backup_amount = $previous_backup;
    } else {
      $previous_backup = $backup_amount;
    }

    unless ($self->_read_until_match($from_pattern,$backup_amount))
     {
      $self->{'END_OF_EMAIL'} = length($self->{'READ_BUFFER'});
      return;
    }

    redo;
  }
}

#-------------------------------------------------------------------------------

# Returns true if a From line found at $from in the buffer starts a new email,
# for an email that starts at $start_of_email: the From line must follow a
# blank line, and not be part of a "Begin Included Message".
sub _STARTS_EMAIL
{
  my ($buffer, $start_of_email, $from, $endline) = @_;

  my $blank_line = "$endline$endline";

  # A quick answer for the usual case: the From line follows a blank line, and
  # there's no "-----" in the email that could start a "Begin Included
  # Message"
  return 1 if $from - $start_of_email >= length($blank_line) &&
    substr($$buffer, $from - length($blank_line), length($blank_line)) eq
      $blank_line &&
    rindex($$buffer, '-----', $from) < $start_of_email;

  my $end_of_string = '';
  my $backup_amount = 100;
  do
  {
    $backup_amount *= 2;
    $backup_amount = $from - $start_of_email
      if $backup_amount > $from - $start_of_email;

    $end_of_string = substr($$buffer, $from-$backup_amount, $backup_amount);
  } while (index($end_of_string, "$endline$endline") == -1 &&
    $backup_amount < $from - $start_of_email);

  return 0 if $end_of_string =~
      /$endline-----(?: Begin Included Message |Original Message)-----$endline[^\r\n]*(?:$endline)*$/i;

  return $end_of_string =~ /$endline$endline$/ ? 1 : 0;
}

#-------------------------------------------------------------------------------

sub _multipart_boundary
{
  my $self = shift;

  my $endline = $self->{'endline'};

  if (substr($self->{'READ_BUFFER'},$self->{'START_OF_EMAIL'},
    $self->{'START_OF_BODY'}-$self->{'START_OF_EMAIL'}) =~
    /^(content-type: *multipart[^\n\r]*$endline( [^\n\r]*$endline)*)/im)
  {
    my $content_type_header = $1;
    $content_type_header =~ s/$endline//g;

    if ($content_type_header =~ /boundary *= *"([^"]*)"/i ||
        $content_type_header =~ /boundary *= *([-0-9A-Za-z'()+_,.\/:=? ]*[-0-9A-Za-z'()+_,.\/:=?])/i)
    {
      return $1
    }
  }

  return undef; ## no critic (ProhibitExplicitReturnUndef)
}

#-------------------------------------------------------------------------------

sub _read_email_parts
{
  my $self = shift;

  my $boundary = $self->_multipart_boundary();

  return 1 unless defined $boundary;

  my $endline = $self->{'endline'};

  # Some messages say they are multipart but have no parts. If the next email
  # starts before the first boundary line, treat this one as having a single
  # part. Otherwise the search below for the closing boundary would read on
  # into later emails, and could take them all as part of this one if a
  # later email uses the same boundary.
  pos($self->{'READ_BUFFER'}) = $self->{'START_OF_BODY'};

  my $opening_boundary = qr/^--\Q$boundary\E[ \t]*$endline/m;
  my $next_email =
    qr/$endline$endline(?=$Mail::Mbox::MessageParser::Config{'from_pattern'})/m;

  if ($self->_read_until_match(qr/$opening_boundary|$next_email/m,0) &&
      $self->{'READ_BUFFER'} !~ /\G$opening_boundary/)
  {
    return 1;
  }

  # RFC 1521 says the boundary can be no longer than 70 characters. Back up a
  # little more than that. Unlike _read_rest_of_email() we don't have to
  # worry about infinite loops here since the pattern is designed to not
  # match falsely.
  $self->_read_until_match(qr/^--\Q$boundary\E--$endline/m,76)
    or return 0;

  return 1;
}

#-------------------------------------------------------------------------------

sub _extract_email_and_finalize
{
  my $self = shift;

  $self->{'email_length'} = $self->{'END_OF_EMAIL'}-$self->{'START_OF_EMAIL'};

  my $email = substr($self->{'READ_BUFFER'}, $self->{'START_OF_EMAIL'},
    $self->{'email_length'});

  $self->_finalize_email(\$email);

  return \$email;
}

#-------------------------------------------------------------------------------

# Like _extract_email_and_finalize(), but without copying the email out of
# the buffer
sub _skip_email_and_finalize
{
  my $self = shift;

  $self->{'email_length'} = $self->{'END_OF_EMAIL'}-$self->{'START_OF_EMAIL'};

  $self->_finalize_email(\substr($self->{'READ_BUFFER'},
    $self->{'START_OF_EMAIL'}, $self->{'email_length'}));

  return;
}

#-------------------------------------------------------------------------------

sub _finalize_email
{
  my $self = shift;
  my $email = shift;

  $self->{'CURRENT_LINE_NUMBER'} += ($$email =~ tr/\n//);
  $self->{'CURRENT_OFFSET'} += $self->{'email_length'};

  $self->{'email_number'}++;

  $self->SUPER::read_next_email();

  return;
}

#-------------------------------------------------------------------------------

sub _read_header
{
  my $self = shift;

  $self->_read_until_match(
    _compiled_pattern($self->{'endline'} x 2),0)
    or return 0;

  $self->{'START_OF_BODY'} =
    pos($self->{'READ_BUFFER'}) + length("$self->{'endline'}$self->{'endline'}");

  return 1;
}

#-------------------------------------------------------------------------------

# The search position is at the start of the pattern when this function
# returns 1.
sub _read_until_match
{
  my $self = shift;
  my $pattern = shift;
  my $backup = shift;

  # Start looking at the end of the buffer, but back up some in case the edge
  # of the newly read buffer contains part of the pattern.
  if (!defined pos($self->{'READ_BUFFER'}) ||
      pos($self->{'READ_BUFFER'}) - $backup <= 0) {
    pos($self->{'READ_BUFFER'}) = 0;
  } else {
    pos($self->{'READ_BUFFER'}) -= $backup;
  }

  while (1)
  {
    # Use the pattern as it is. Wrapping it in more parentheses would make a
    # new pattern, and perl would compile it again on every call.
    if ($self->{'READ_BUFFER'} =~ m/$pattern/g)
    {
      pos($self->{'READ_BUFFER'}) = $-[0];
      return 1;
    }

    # Search again from the last newline before the new data, so that a
    # match that starts in the old data and ends in the new data is found.
    # The patterns are anchored at the start of a line or begin with a
    # newline, so the last line of the old data is the most that can hold
    # the start of a match, however long that line is. Back up at least
    # $backup characters, as before.
    my $old_length = length($self->{'READ_BUFFER'});
    my $search_start = $old_length - $backup;
    my $last_newline = rindex($self->{'READ_BUFFER'}, "\n", $old_length - 1);
    $search_start = $last_newline
      if $last_newline >= 0 && $last_newline < $search_start;
    $search_start = 0 if $search_start < 0 || $last_newline < 0;

    # Read at least as much new data as we will search again. Otherwise a
    # very long last line (or data with no newlines at all) is searched
    # again after every chunk, and the time taken grows with the square of
    # the line's length.
    my $amount_to_read = $old_length - $search_start;
    $amount_to_read = $self->{'READ_CHUNK_SIZE'}
      if $amount_to_read < $self->{'READ_CHUNK_SIZE'};

    pos($self->{'READ_BUFFER'}) = $old_length;

    unless ($self->_read_chunk($amount_to_read)) {
      $self->{'END_OF_EMAIL'} = length($self->{'READ_BUFFER'});
      return 0;
    }

    pos($self->{'READ_BUFFER'}) = $search_start;
  }
}

#-------------------------------------------------------------------------------

# Maintains pos($self->{'READ_BUFFER'}). Reads $amount_to_read bytes, or
# READ_CHUNK_SIZE bytes if it isn't given.
sub _read_chunk
{
  my $self = shift;
  my $amount_to_read = shift;

  my $search_position = pos($self->{'READ_BUFFER'});

  # Can't use sysread because it doesn't work with ungetc
  if ($self->{'READ_CHUNK_SIZE'} == 0)
  {
    local $/ = undef;

    return 0 if eof $self->{'file_handle'};

    # < $self->{'file_handle'} > doesn't work, so we use readline
    $self->{'READ_BUFFER'} = readline($self->{'file_handle'});
    pos($self->{'READ_BUFFER'}) = $search_position;
    return 1;
  }
  else
  {
    $amount_to_read = $self->{'READ_CHUNK_SIZE'}
      unless defined $amount_to_read;

    my $total_amount_read = 0;
    my $amount_read = 0;

    while ($total_amount_read < $amount_to_read)
    {
      $amount_read = read($self->{'file_handle'}, $self->{'READ_BUFFER'},
        $amount_to_read - $total_amount_read,
        length($self->{'READ_BUFFER'}));

      pos($self->{'READ_BUFFER'}) = $search_position;

      if ($amount_read == 0)
      {
        return 1 unless $total_amount_read == 0;

        return 0;
      }

      $total_amount_read += $amount_read;
    }

    return 1;
  }
}

#-------------------------------------------------------------------------------

1;

__END__

# --------------------------------------------------------------------------

=head1 NAME

Mail::Mbox::MessageParser::Perl - A Perl-based mbox folder reader

=head1 SYNOPSIS

  #!/usr/bin/perl

  use Mail::Mbox::MessageParser;

  my $filename = 'mail/saved-mail';
  my $filehandle = new FileHandle($filename);

  my $folder_reader =
    new Mail::Mbox::MessageParser( {
      'file_name' => $filename,
      'file_handle' => $filehandle,
    } );

  die $folder_reader unless ref $folder_reader;

  # Any newlines or such before the start of the first email
  my $prologue = $folder_reader->prologue;
  print $prologue;

  # This is the main loop. It's executed once for each email
  while(!$folder_reader->end_of_file());
  {
    my $email = $folder_reader->read_next_email();
    print $$email;
  }

=head1 DESCRIPTION

This module implements a Perl-based mbox folder reader.  Users must not
instantiate this class directly--use Mail::Mbox::MessageParser instead. The
base MessageParser module will automatically manage the use of faster
implementations if they can be used.

=head2 METHODS AND FUNCTIONS

The following methods and functions are specific to the
Mail::Mbox::MessageParser::Perl package. For additional inherited ones, see
the Mail::Mbox::MessageParser documentation.

=over 4

=item $ref = new( { 'file_name' => <mailbox file name>,
                    'file_handle' => <mailbox file handle> });

    <file_name> - The full filename of the mailbox
    <file_handle> - An opened file handle for the mailbox

The constructor for the class takes two parameters. The optional I<file_name>
parameter is the filename of the mailbox. The required I<file_handle> argument
is the opened file handle to the mailbox. 

Returns a reference to a Mail::Mbox::MessageParser object, or a string
describing the error.

=item end_of_file()

=item reset()

=item read_next_email()

=item read_next_email_matching()

These methods are overridden in this subclass of Mail::Mbox::MessageParser.

=back


=head1 BUGS

No known bugs.

Please report bugs and suggestions at
L<https://github.com/coppit/mail-mbox-messageparser/issues>.


=head1 AUTHOR

David Coppit <david@coppit.org>.


=head1 LICENSE

This code is distributed under the GNU General Public License (GPL) Version 2.
See the file LICENSE in the distribution for details.


=head1 HISTORY

This code was originally part of the grepmail distribution. See
http://grepmail.sf.net/ for previous versions of grepmail which included early
versions of this code.


=head1 SEE ALSO

Mail::Mbox::MessageParser

=cut
