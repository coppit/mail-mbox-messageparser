package Mail::Mbox::MessageParser::Cache;

use 5.008001;
use strict;
use warnings;
use Carp;

use Mail::Mbox::MessageParser;
use Mail::Mbox::MessageParser::MetaInfo;

our $VERSION = '1.3003';
our ($_DEBUG, @ISA, $_CACHE);

@ISA = qw( Exporter Mail::Mbox::MessageParser );

*_ENTRY_STILL_VALID = \&Mail::Mbox::MessageParser::MetaInfo::_ENTRY_STILL_VALID;
sub _ENTRY_STILL_VALID;

*_CACHE = \$Mail::Mbox::MessageParser::MetaInfo::_CACHE;
*_WRITE_CACHE = \&Mail::Mbox::MessageParser::MetaInfo::WRITE_CACHE;
*_INITIALIZE_ENTRY = \&Mail::Mbox::MessageParser::MetaInfo::_INITIALIZE_ENTRY;
sub _WRITE_CACHE;
sub _INITIALIZE_ENTRY;

*_DEBUG = \$Mail::Mbox::MessageParser::_DEBUG;
*_dprint = \&Mail::Mbox::MessageParser::_dprint;
sub _dprint;

#-------------------------------------------------------------------------------

sub new
{
  my ($proto, $self) = @_;

  carp "Need file_name option" unless defined $self->{'file_name'};
  carp "Need file_handle option" unless defined $self->{'file_handle'};

  carp "Call SETUP_CACHE() before calling new()"
    unless exists $Mail::Mbox::MessageParser::MetaInfo::_CACHE_OPTIONS{'file_name'};

  bless ($self, __PACKAGE__);

  $self->_init();

  return $self;
}

#-------------------------------------------------------------------------------

sub _init
{
  my $self = shift;

  _WRITE_CACHE();

  $self->SUPER::_init();

  _INITIALIZE_ENTRY($self->{'file_name'});
}

#-------------------------------------------------------------------------------

sub reset
{
  my $self = shift;

  $self->SUPER::reset();

  delete $self->{'CACHE_BUFFER'};

  # If we're in the middle of parsing this file, we need to reset the cache
  _INITIALIZE_ENTRY($self->{'file_name'});
}

#-------------------------------------------------------------------------------

sub _read_prologue
{
  my $self = shift;

  _dprint "Reading mailbox prologue using cache";

  my $prologue_length = $_CACHE->{$self->{'file_name'}}{'emails'}[0]{'offset'};

  my $total_amount_read = 0;
  do {
    $total_amount_read += read($self->{'file_handle'}, $self->{'prologue'},
      $prologue_length-$total_amount_read, $total_amount_read);
  } while ($total_amount_read != $prologue_length);
}

#-------------------------------------------------------------------------------

# Reads blocks of whole emails, using the cached email boundaries, and
# searches each block for the pattern, so emails before a match are skipped
# without being read one at a time.
sub read_next_email_matching
{
  my $self = shift;
  my $pattern = shift;

  $pattern = qr/$pattern/m unless ref $pattern eq 'Regexp';

  # The most to read at once, unless one email is longer
  my $block_size =
    16 * ($Mail::Mbox::MessageParser::Config{'read_chunk_size'} || 65536);

  until ($self->end_of_file())
  {
    return $self->SUPER::read_next_email_matching($pattern)
      unless defined $self->{'file_name'} &&
        _ENTRY_STILL_VALID($self->{'file_name'});

    my $emails = $_CACHE->{$self->{'file_name'}}{'emails'};
    my $number = $self->{'email_number'};

    unless (defined $self->{'CACHE_BUFFER'})
    {
      # Let read_next_email() deal with an email it would complain about
      unless ($emails->[$number]{'validated'})
      {
        my $email = $self->read_next_email();
        return $email if defined $email && $$email =~ $pattern;
        next;
      }

      $self->_fill_cache_buffer($emails, $block_size);
    }

    my $buffer = \$self->{'CACHE_BUFFER'};
    my $buffer_start = $self->{'CACHE_BUFFER_OFFSET'};
    my $last = $self->{'CACHE_BUFFER_LAST'};

    pos($$buffer) = $self->{'CACHE_BUFFER_POSITION'};

    unless ($$buffer =~ m/$pattern/g)
    {
      # No match in the rest of the buffer
      $self->{'email_number'} = $last + 1;
      delete $self->{'CACHE_BUFFER'};
      next;
    }

    my $match_start = $-[0];
    my $match_end = $+[0];

    $number++ while $number < $last &&
      $emails->[$number + 1]{'offset'} - $buffer_start <= $match_start;

    my $email_start = $emails->[$number]{'offset'} - $buffer_start;
    my $email_end = $email_start + $emails->[$number]{'length'};

    my $email = substr($$buffer, $email_start, $email_end - $email_start);

    $self->{'CACHE_BUFFER_POSITION'} = $email_end;
    delete $self->{'CACHE_BUFFER'} if $email_end >= length($$buffer);

    $self->{'email_number'} = $number + 1;

    # A match that ends in the email doesn't need checking again
    next unless $match_end <= $email_end || $email =~ $pattern;

    $self->{'email_line_number'} = $emails->[$number]{'line_number'};
    $self->{'email_offset'} = $emails->[$number]{'offset'};
    $self->{'email_length'} = $emails->[$number]{'length'};

    return \$email;
  }

  return undef; ## no critic (ProhibitExplicitReturnUndef)
}

#-------------------------------------------------------------------------------

# Reads whole emails, starting with the next one, up to $block_size bytes or
# one email, whichever is more
sub _fill_cache_buffer
{
  my $self = shift;
  my $emails = shift;
  my $block_size = shift;

  my $first = $self->{'email_number'};
  my $block_start = $emails->[$first]{'offset'};

  my $last = $first;
  $last++ while $last + 1 <= $#$emails &&
    $emails->[$last + 1]{'validated'} &&
    $emails->[$last + 1]{'offset'} + $emails->[$last + 1]{'length'} -
      $block_start <= $block_size;

  my $block_length =
    $emails->[$last]{'offset'} + $emails->[$last]{'length'} - $block_start;

  my $block = '';
  while (length($block) < $block_length)
  {
    read($self->{'file_handle'}, $block, $block_length - length($block),
      length($block)) or last;
  }

  @$self{qw(CACHE_BUFFER CACHE_BUFFER_POSITION CACHE_BUFFER_OFFSET
    CACHE_BUFFER_LAST)} = ($block, 0, $block_start, $last);

  return;
}

#-------------------------------------------------------------------------------

# Returns up to $length bytes of what read_next_email_matching() read ahead
sub _take_from_cache_buffer
{
  my $self = shift;
  my $length = shift;

  return '' unless defined $self->{'CACHE_BUFFER'};

  my $data = substr($self->{'CACHE_BUFFER'},
    $self->{'CACHE_BUFFER_POSITION'}, $length);

  $self->{'CACHE_BUFFER_POSITION'} += length($data);

  delete $self->{'CACHE_BUFFER'}
    if $self->{'CACHE_BUFFER_POSITION'} >= length($self->{'CACHE_BUFFER'});

  return $data;
}

#-------------------------------------------------------------------------------

sub _unread_cache_buffer
{
  my $self = shift;

  return unless defined $self->{'CACHE_BUFFER'};

  $self->{'file_handle'}->ungets(
    substr($self->{'CACHE_BUFFER'}, $self->{'CACHE_BUFFER_POSITION'}));

  delete $self->{'CACHE_BUFFER'};
}

#-------------------------------------------------------------------------------

sub end_of_file
{
  my $self = shift;

  return 0 if defined $self->{'CACHE_BUFFER'};

  return $self->SUPER::end_of_file();
}

#-------------------------------------------------------------------------------

sub read_next_email
{
  my $self = shift;

	my $entry_became_invalidated = 0;

  unless (defined $self->{'file_name'} && _ENTRY_STILL_VALID($self->{'file_name'}))
  {
		$entry_became_invalidated = 1;

    # Patch up the data structures for the Perl implementation
    $self->{'CURRENT_LINE_NUMBER'} =
      $_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'line_number'};
    $self->{'CURRENT_OFFSET'} =
      $_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'offset'};
    $self->{'READ_CHUNK_SIZE'} =
      $Mail::Mbox::MessageParser::Config{'read_chunk_size'};
    $self->{'READ_BUFFER'} = '';
    $self->{'END_OF_EMAIL'} = 0;

    # Invalidate the remaining data
    $#{ $_CACHE->{$self->{'file_name'}}{'emails'} } = $self->{'email_number'};

    # Give back what read_next_email_matching() read ahead
    $self->_unread_cache_buffer();

    bless ($self, 'Mail::Mbox::MessageParser::Perl');

    return $self->read_next_email();
  }

  return undef if $self->end_of_file(); ## no critic (ProhibitExplicitReturnUndef)

  $self->{'email_line_number'} =
    $_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'line_number'};
  $self->{'email_offset'} =
    $_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'offset'};

  my $email = '';

  $self->{'email_length'} =
    $_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'length'};

  $email = $self->_take_from_cache_buffer($self->{'email_length'});

  {
    my $total_amount_read = length($email);
    while ($total_amount_read != $self->{'email_length'}) {
      $total_amount_read += read($self->{'file_handle'}, $email,
        $self->{'email_length'}-$total_amount_read, $total_amount_read);
    }
  }

  unless ($_CACHE->{$self->{'file_name'}}{'emails'}[$self->{'email_number'}]{'validated'}) {
	  my $current_time = localtime;
		my $email_last_modified_time = localtime((stat($self->{'file_name'}))[9]);
		my $cache_last_modified_time =
			localtime((stat($Mail::Mbox::MessageParser::MetaInfo::_CACHE_OPTIONS{'file_name'}))[9]);

		die <<EOF;
Cache data not validated. This should not occur. Please send an email to
david\@coppit.org with the following information.

Debugging info:
- Current time: $current_time
- Email file: $self->{'file_name'}
- Email file last modified time: $email_last_modified_time
- Cache file: $Mail::Mbox::MessageParser::MetaInfo::_CACHE_OPTIONS{'file_name'}
- Cache file last modified time: $cache_last_modified_time
- Email number: $self->{'email_number'}
- Email line number: $self->{'email_line_number'}
- Email offset: $self->{'email_offset'}
- Email length: $self->{'email_length'}
- Entry became invalidated?: $entry_became_invalidated

It would also be really helpful if you could send the cache and email file,
but I realize that many would not be comfortable doing that.
EOF
  }

  $self->{'email_number'}++;

  $self->SUPER::read_next_email();

  return \$email;
}

#-------------------------------------------------------------------------------

sub _print_debug_information
{
  return unless $_DEBUG;

  my $self = shift;

  $self->SUPER::_print_debug_information();

  _dprint "Valid cache entry exists: " .
    ($#{ $_CACHE->{$self->{'file_name'}}{'emails'} } != -1 ? "Yes" : "No");
}

1;

__END__

# --------------------------------------------------------------------------

=head1 NAME

Mail::Mbox::MessageParser::Cache - A cache-based mbox folder reader

=head1 SYNOPSIS

  #!/usr/bin/perl

  use Mail::Mbox::MessageParser;

  my $filename = 'mail/saved-mail';
  my $filehandle = new FileHandle($filename);

  # Set up cache
  Mail::Mbox::MessageParser::SETUP_CACHE(
    { 'file_name' => '/tmp/cache' } );

  my $folder_reader =
    new Mail::Mbox::MessageParser( {
      'file_name' => $filename,
      'file_handle' => $filehandle,
      'enable_cache' => 1,
    } );

  die $folder_reader unless ref $folder_reader;
  
  warn "No cached information"
    if $Mail::Mbox::MessageParser::Cache::UPDATING_CACHE;

  # Any newlines or such before the start of the first email
  my $prologue = $folder_reader->prologue;
  print $prologue;

  # This is the main loop. It's executed once for each email
  while(!$folder_reader->end_of_file());
  {
    my $email = $folder_reader->read_next_email();
    print $email;
  }

=head1 DESCRIPTION

This module implements a cached-based mbox folder reader. It can only be used
when cache information already exists. Users must not instantiate this class
directly--use Mail::Mbox::MessageParser instead. The base MessageParser module
will automatically manage the use of cache and non-cache implementations.

=head2 METHODS AND FUNCTIONS

The following methods and functions are specific to the
Mail::Mbox::MessageParser::Cache package. For additional inherited ones, see
the Mail::Mbox::MessageParser documentation.

=over 4

=item $ref = new( { 'file_name' => <mailbox file name>,
                    'file_handle' => <mailbox file handle>, });

    <file_name> - The full filename of the mailbox
    <file_handle> - An opened file handle for the mailbox

The constructor for the class takes two parameters. I<file_name> is the
filename of the mailbox. This will be used as the cache key, so it's important
that it fully defines the path to the mailbox. The I<file_handle> argument is
the opened file handle to the mailbox. Both arguments are required.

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
