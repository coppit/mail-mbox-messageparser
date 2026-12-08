package Mail::Mbox::MessageParser::MetaInfo;

use 5.008001;
use strict;
use warnings;
use Carp;

use Mail::Mbox::MessageParser;

our $VERSION = '0.0201';
our ($_DEBUG, @ISA, $_CACHE, %_CACHE_OPTIONS, $UPDATING_CACHE);

@ISA = qw( Exporter );

*_DEBUG = \$Mail::Mbox::MessageParser::_DEBUG;
*_dprint = \&Mail::Mbox::MessageParser::_dprint;
sub _dprint;

# The class-wide cache, which will be read and written when necessary. i.e.
# read when an folder reader object is created which uses caching, and
# written when a different cache is specified, or when the program exits, 
$_CACHE = {};

%_CACHE_OPTIONS = ();

$UPDATING_CACHE = 0;

#-------------------------------------------------------------------------------

sub _LOAD_STORABLE
{
  if (eval {require Storable})
  {
    import Storable;
    return 1;
  }
  else
  {
    return 0;
  }
}

#-------------------------------------------------------------------------------

sub SETUP_CACHE
{
  my $cache_options = shift;

  carp "Need file_name option" unless defined $cache_options->{'file_name'};

  return "Can not load " . __PACKAGE__ . ": Storable is not installed.\n"
    unless _LOAD_STORABLE();
  
  # Load Storable if we need to
  # See if the client is setting up a different cache
  if (exists $_CACHE_OPTIONS{'file_name'} &&
    $cache_options->{'file_name'} ne $_CACHE_OPTIONS{'file_name'})
  {
    _dprint "New cache file specified--writing old cache if necessary.";
    WRITE_CACHE();
    $_CACHE = {};
  }

  %_CACHE_OPTIONS = %$cache_options;

  _READ_CACHE();

  return 'ok';
}

#-------------------------------------------------------------------------------

sub CLEAR_CACHE
{
  unlink $_CACHE_OPTIONS{'file_name'}
    if defined $_CACHE_OPTIONS{'file_name'} && -f $_CACHE_OPTIONS{'file_name'};

  $_CACHE = {};
  $UPDATING_CACHE = 1;
}

#-------------------------------------------------------------------------------

sub _INITIALIZE_ENTRY
{
  my $file_name = shift;

  my @stat = stat $file_name;

  return 0 unless @stat;

  my $size = $stat[7];
  my $time_stamp = $stat[9];


  if (exists $_CACHE->{$file_name} &&
      (defined $_CACHE->{$file_name}{'size'} &&
       defined $_CACHE->{$file_name}{'time_stamp'} &&
       $_CACHE->{$file_name}{'size'} == $size &&
       $_CACHE->{$file_name}{'time_stamp'} == $time_stamp))
  {
    _dprint "Cache is valid";

    # TODO: For now, if we re-initialize, we start over. Fix this so that we
    # can use partial cache information.
    if ($UPDATING_CACHE)
    {
      _dprint "Resetting cache entry for \"$file_name\"\n";

      # Reset the cache entry for this file
      _RESET_ENTRY($file_name, $size, $time_stamp);
    }
  }
  elsif (!$UPDATING_CACHE && exists $_CACHE->{$file_name} &&
    _MAILBOX_GREW($file_name, $size))
  {
    _dprint "Mailbox \"$file_name\" grew. Using the cache for the emails " .
      "that were already there";

    # The Cache implementation reads the cached emails but the last, then
    # hands off to the Perl implementation to read the last one again, along
    # with the new data, and cache them. The new data may continue the last
    # email (a blank line, or the rest of an email that was being written).
    $_CACHE->{$file_name}{'size'} = $size;
    $_CACHE->{$file_name}{'time_stamp'} = $time_stamp;
  }
  else
  {
    if (exists $_CACHE->{$file_name})
    {
      _dprint "Size or time stamp has changed for file \"" .
        $file_name . "\". Invalidating cache entry";
    }
    else
    {
      _dprint "Cache is invalid: \"$file_name\" has not yet been parsed";
    }

    _RESET_ENTRY($file_name, $size, $time_stamp);

    $UPDATING_CACHE = 1;
  }
}

#-------------------------------------------------------------------------------

sub _RESET_ENTRY
{
  my $file_name = shift;
  my $size = shift;
  my $time_stamp = shift;

  $_CACHE->{$file_name} = {
    'size' => $size,
    'time_stamp' => $time_stamp,
    'emails' => [],
    'modified' => 0,
  };
}

#-------------------------------------------------------------------------------

# The number of bytes of the mailbox that the cached emails cover, or undef
# if there are no cached emails.
sub _CACHED_LENGTH
{
  my $file_name = shift;

  my $emails = $_CACHE->{$file_name}{'emails'};

  return undef unless defined $emails && @$emails && ## no critic (ProhibitExplicitReturnUndef)
    defined $emails->[-1]{'offset'} && defined $emails->[-1]{'length'};

  return $emails->[-1]{'offset'} + $emails->[-1]{'length'};
}

#-------------------------------------------------------------------------------

# Returns true if the mailbox is bigger than the part that the cached emails
# cover. If the mailbox was changed in some other way than by appending to it,
# the Cache implementation will notice that a cached email no longer ends
# where the next one starts.
sub _MAILBOX_GREW
{
  my $file_name = shift;
  my $size = shift;

  my $cached_length = _CACHED_LENGTH($file_name);

  return defined $cached_length && $size > $cached_length;
}

#-------------------------------------------------------------------------------

# Called by the Perl implementation when it has read and cached the last email
# of the mailbox.
sub _FINISH_ENTRY
{
  my $file_name = shift;

  my $entry = $_CACHE->{$file_name};

  my @stat = stat $file_name;
  my $cached_length = _CACHED_LENGTH($file_name);

  # The mailbox could have grown while it was read, so record the part that
  # the cached emails cover. If it's smaller than the mailbox, the next run
  # reads the last cached email again, along with the rest.
  $entry->{'size'} = defined $cached_length ? $cached_length : $stat[7];
  $entry->{'time_stamp'} = $stat[9];

  $entry->{'modified'} = 1;
}

#-------------------------------------------------------------------------------

# Throws away the cache entry for a mailbox, so that the next run parses it
# again from the start.
sub _INVALIDATE_ENTRY
{
  my $file_name = shift;

  _RESET_ENTRY($file_name, undef, undef);

  # Write the invalidated entry to the cache file
  $_CACHE->{$file_name}{'modified'} = 1;
}

#-------------------------------------------------------------------------------

sub _ENTRY_STILL_VALID
{
  my $file_name = shift;

  return 0 unless exists $_CACHE->{$file_name} &&
    defined $_CACHE->{$file_name}{'size'} &&
    defined $_CACHE->{$file_name}{'time_stamp'} &&
    # Sanity check the cache to ensure we can at least determine the prologue
    # length.
    defined $_CACHE->{$file_name}{'emails'}[0]{'offset'};

  my @stat = stat $file_name;

  return 0 unless @stat;

  my $size = $stat[7];
  my $time_stamp = $stat[9];

  return ($_CACHE->{$file_name}{'size'} == $size &&
    $_CACHE->{$file_name}{'time_stamp'} == $time_stamp);
}

#-------------------------------------------------------------------------------

sub _READ_CACHE
{
  my $self = shift;

  return unless -f $_CACHE_OPTIONS{'file_name'};

  _dprint "Reading cache";

  # Unserialize using Storable
  local $@;

  my $data;
  eval { $data = retrieve($_CACHE_OPTIONS{'file_name'}) };

  if ($@)
  {
    $_CACHE = {};
    _dprint "Invalid cache detected, and will be ignored.";
    _dprint "Message from Storable module: \"$@\"";
    return;
  }

  # Each release of the module starts with a new cache, in case it parses
  # some mailboxes differently than the release that made the cache.
  unless (ref $data eq 'HASH' && defined $data->{'module_version'} &&
    !ref $data->{'module_version'} &&
    $data->{'module_version'} eq $Mail::Mbox::MessageParser::VERSION &&
    ref $data->{'mailboxes'} eq 'HASH')
  {
    $_CACHE = {};
    _dprint "Cache was made by a different version of " .
      "Mail::Mbox::MessageParser, and will be ignored.";
    return;
  }

  $_CACHE = $data->{'mailboxes'};
}

#-------------------------------------------------------------------------------

sub WRITE_CACHE
{
  # In case this is called during cleanup following an error loading
  # Storable
  return unless defined $Storable::VERSION;

  return if $UPDATING_CACHE;

  # TODO: Make this cache separate files instead of one big file, to improve
  # performance.
  my $cache_modified = 0;

  foreach my $file_name (keys %$_CACHE)
  {
    if ($_CACHE->{$file_name}{'modified'})
    {
      $cache_modified = 1;
      $_CACHE->{$file_name}{'modified'} = 0;
    }
  }

  unless ($cache_modified)
  {
    _dprint "Cache not modified, so no writing is necessary";
    return;
  }

  _dprint "Cache was modified, so writing is necessary";

  # The mail box cache may contain sensitive information, so protect it
  # from prying eyes.
  my $oldmask = umask(077);

  # Serialize using Storable
  store({
      'module_version' => $Mail::Mbox::MessageParser::VERSION,
      'mailboxes' => $_CACHE,
    }, $_CACHE_OPTIONS{'file_name'});

  umask($oldmask);
}

#-------------------------------------------------------------------------------

# Write the cache when the program exits
sub END
{
  _dprint "Exiting and writing cache if necessary"
    if defined(&_dprint);

  WRITE_CACHE();
}

1;

__END__

# --------------------------------------------------------------------------

=head1 NAME

Mail::Mbox::MessageParser::MetaInfo - A cache for folder metadata

=head1 DESCRIPTION

This module implements a cache for meta-information for mbox folders. The
information includes such items such as the file position, the line number,
and the byte offset of the start of each email.

=head2 METHODS AND FUNCTIONS

=over 4

=item SETUP_CACHE(...)

  SETUP_CACHE( { 'file_name' => <cache file name> } );

  <cache file name> - the file name of the cache

Call this function once to set up the cache before creating any parsers. You
must provide the location to the cache file. There is no default value.

Returns an error string or 1 if there is no error.

=item CLEAR_CACHE();

Use this function to clear the cache and delete the cache file.  Normally you
should not need to clear the cache--the module will automatically update the
cache when the mailbox changes. Call this function after I<SETUP_CACHE>.


=item WRITE_CACHE();

Use this function to force the module to write the in-memory cache information
to the cache file. Normally you do not need to do this--the module will
automatically write the information when the program exits.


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
