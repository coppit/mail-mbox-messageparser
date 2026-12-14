use strict;
use warnings;

use Test::More;
use File::Spec;
use File::Temp ();
use Config;
use Mail::Mbox::MessageParser::Config;

# Looking for programs in the PATH: an executable file is found, a file that can't be run and a folder of the same
# name are skipped, and earlier PATH entries win.

my $windows = $^O eq 'MSWin32';

my $first = File::Temp::tempdir(CLEANUP => 1);
my $second = File::Temp::tempdir(CLEANUP => 1);

# Creates a file, executable unless $executable is false
sub make_file
{
  my ($path, $executable) = @_;

  open my $fh, '>', $path or die "Can't create $path: $!";
  print $fh "#!/bin/sh\nexit 0\n";
  close $fh;

  chmod($executable ? 0755 : 0644, $path);

  return;
}

my $extension = $windows ? '.bat' : '';

# "both" is in both folders, so the first one wins
make_file(File::Spec->catfile($first, "both$extension"), 1);
make_file(File::Spec->catfile($second, "both$extension"), 1);

# "later" is a folder in the first and a program in the second
mkdir File::Spec->catdir($first, "later$extension") or die "Can't create folder: $!";
make_file(File::Spec->catfile($second, "later$extension"), 1);

# "plain" can't be run (Windows goes by the extension, so it has none there)
make_file(File::Spec->catfile($first, 'plain'), 0);

{
  local $ENV{'PATH'} = join($Config{'path_sep'}, $first, $second);

  is(Mail::Mbox::MessageParser::Config::_search_path('both'), File::Spec->catfile($first, "both$extension"),
    'The first folder in the PATH wins');
  is(Mail::Mbox::MessageParser::Config::_search_path('later'), File::Spec->catfile($second, "later$extension"),
    'A folder of the same name is skipped');
  is(Mail::Mbox::MessageParser::Config::_search_path('plain'), undef, "A file that can't be run isn't found");
  is(Mail::Mbox::MessageParser::Config::_search_path('missing'), undef, "A missing program isn't found");

  if ($windows)
  {
    is(Mail::Mbox::MessageParser::Config::_search_path('both.bat'), File::Spec->catfile($first, 'both.bat'),
      'A name with its extension is found');
  }
}

done_testing();
