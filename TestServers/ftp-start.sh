#!/bin/sh
vsftpd /etc/vsftpd/vsftpd-plain.conf &
vsftpd /etc/vsftpd/vsftpd-explicit.conf &
vsftpd /etc/vsftpd/vsftpd-implicit.conf &
vsftpd /etc/vsftpd/vsftpd-badcert.conf &
wait
