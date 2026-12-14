# otel-shell RPM spec. Built by packaging/build-rpm.sh, which defines:
#   pkg_version   upstream version
#   srcroot       path of the source tree
#   pkg_license   license identifier (default: Apache-2.0)
#   pkg_url       project URL
# The package is noarch (shell scripts) and installs on RHEL/Rocky/Alma 8+, Fedora, Amazon Linux.

%{!?pkg_license: %global pkg_license Apache-2.0}
%{!?pkg_url: %global pkg_url https://github.com}

Name:           otel-shell
Version:        %{pkg_version}
Release:        1
Summary:        OpenTelemetry logs, traces and metrics for shell scripts
License:        %{pkg_license}
URL:            %{pkg_url}
BuildArch:      noarch
Requires:       bash
Requires:       curl
Requires:       /usr/bin/awk
Requires:       /usr/bin/sed
Recommends:     openssl

%description
A single-file OpenTelemetry SDK for bash and zsh that sends logs, traces and
metrics to any OTLP/HTTP endpoint using a JSON payload. Includes otel-wrap,
which runs a command and ships its stdout and stderr as logs.

%prep
# nothing to unpack: the build script points srcroot at the source tree

%build
# nothing to build

%install
sh %{srcroot}/packaging/install.sh %{buildroot} %{_prefix}

%files
%{_datadir}/otel-shell/otel.sh
%{_bindir}/otel-wrap
%{_mandir}/man3/otel.sh.3*
%{_docdir}/otel-shell

%changelog
