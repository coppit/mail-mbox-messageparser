package Mail::Mbox::MessageParser::Config;

use 5.008001;
use strict;
use warnings;

use IPC::Cmd ();

our $VERSION = '0.0103';
our %Config;

# Find a program when the module is loaded. An environment variable such as
# MMMP_GZIP overrides the search: set it to the program's path to use that
# program, or to an empty string to disable it. Otherwise the program is
# looked for in the PATH, as IPC::Cmd's can_run() does it. Returns undef if
# it isn't found.
sub _find_program
{
  my $name = shift;

  my $variable = 'MMMP_' . uc $name;
  if (defined $ENV{$variable})
  {
    return $ENV{$variable} eq '' ? undef : $ENV{$variable};
  }

  # Older versions of IPC::Cmd return an empty string, not undef, when the
  # program isn't found
  my $path = IPC::Cmd::can_run($name);
  return defined $path && $path ne '' ? $path : undef;
}

%Mail::Mbox::MessageParser::Config = (
  'programs' => {
    'bzip' => _find_program('bzip2'),
    'bzip2' => _find_program('bzip2'),
    'cat' => _find_program('cat'),
    'diff' => _find_program('diff'),
    # Grep support is disabled
    'grep' => undef,
    'gzip' => _find_program('gzip'),
    'lzip' => _find_program('lzip'),
    'xz' => _find_program('xz'),
  },

  'max_testchar_buffer_size' => 1048576,

  'read_chunk_size' => 65536,

  'from_pattern' => q/(?mx)^
    (From\s
      # Skip names, months, days
      (?> [^:\n]+ )
      # Match time
      (?: :\d\d){1,2}
      # Match time zone (EST), hour shift (+0500), and-or year
      (?: \s+ (?: [A-Z]{2,6} | [+-]?\d{4} ) ){1,3}
      # smail compatibility
      (\sremote\sfrom\s.*)?
    )/,

);

1;

__END__

# --------------------------------------------------------------------------

=head1 NAME

Mail::Mbox::MessageParser::Config - An internal configuration class

=cut
