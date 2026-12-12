use 5.034;
use strict;
use warnings;
use ExtUtils::MakeMaker;

my $can_xs = 0;
if ( !$ENV{SELECTO_PUREPERL} ) {
    $can_xs = eval {
        require ExtUtils::CBuilder;
        ExtUtils::CBuilder->new( quiet => 1 )->have_compiler ? 1 : 0;
    } ? 1 : 0;
}

WriteMakefile(
    NAME             => 'Selecto',
    EXE_FILES        => ['bin/selecto-domain'],
    VERSION_FROM     => 'lib/Selecto.pm',
    ABSTRACT_FROM    => 'lib/Selecto.pm',
    AUTHOR           => 'Chris Rohlfs <seeken@gmail.com>',
    LICENSE          => 'artistic_2',
    MIN_PERL_VERSION => '5.034',
    ( $can_xs ? ( LIBS => ['-lm'] ) : ( XS => {}, C => [] ) ),
    PREREQ_PM        => {
        'DBI'         => '1.652',
        'DateTime::TimeZone' => 0,
        'DateTime' => 0,
        'Digest::SHA' => 0,
        'Encode'      => 0,
        'File::Temp'  => 0,
        'File::Find'  => 0,
        'Hash::Util::FieldHash' => 0,
        'JSON::PP'    => '4.06',
        'Cpanel::JSON::XS' => '4.38',
        'Math::BigInt' => 0,
        'Math::BigRat' => 0,
        'Math::BigFloat' => 0,
        'MIME::Base64' => 0,
        'Mojolicious' => '9.49',
        'Scalar::Util'=> 0,
        'Storable'    => 0,
        'Unicode::Normalize' => 0,
        'Text::CSV'   => '2.04',
        'Time::HiRes' => 0,
    },
    CONFIGURE_REQUIRES => {
        'ExtUtils::MakeMaker' => '6.64',
    },
    TEST_REQUIRES => {
        'Test::More' => 0,
    },
    META_MERGE => {
        'meta-spec' => { version => 2 },
        # 4.80 reorders canonical keys outside the BMP (breaks canonical encoding and fingerprints).
        prereqs => { runtime => { requires => { 'Cpanel::JSON::XS' => '>= 4.38, < 4.80' } } },
        resources => {
            repository => {
                type => 'git',
                url  => 'https://github.com/seeken/selecto-perl.git',
                web  => 'https://github.com/seeken/selecto-perl',
            },
            bugtracker => {
                web => 'https://github.com/seeken/selecto-perl/issues',
            },
        },
        no_index => {
            directory => [qw(t docs script)],
        },
        optional_features => {
            xlsx => {
                description => 'XLSX query response export',
                prereqs => { runtime => { requires => { 'Excel::Writer::XLSX' => '1.10' } } },
            },
            postgresql => {
                description => 'PostgreSQL execution and certification',
                prereqs => { runtime => { requires => { 'DBD::Pg' => '>= 3.21.2' } } },
            },
            mysql => {
                description => 'MySQL execution and certification',
                prereqs => { runtime => { requires => { 'DBD::MariaDB' => '1.24' } } },
            },
            mariadb => {
                description => 'MariaDB execution and certification',
                prereqs => { runtime => { requires => { 'DBD::MariaDB' => '1.24' } } },
            },
            sqlite => {
                description => 'SQLite execution and certification',
                prereqs => { runtime => { requires => { 'DBD::SQLite' => '1.64' } } },
            },
            duckdb => {
                description => 'DuckDB execution and certification',
                prereqs => { runtime => { requires => { 'DBD::DuckDB' => '0.16' } } },
            },
        },
    },
);
