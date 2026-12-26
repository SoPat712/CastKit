# Security

## Reporting a vulnerability

Please don't open a public issue for a security problem. Email **castkit@joshpatra.me** and include:

- what the problem is and what someone could do with it,
- the steps or a proof of concept to reproduce it,
- the CastKit version or commit, and the device it happened with, if any.

You'll get an answer within a few days. Once there's a fix, you get credit for the report, unless you'd rather stay
anonymous.

## Scope

CastKit decides whether a device is a genuine Cast device and then sends it media URLs, often with a token in them. In
scope is anything that lets a device pass that check without being genuine, that sends it something before the check is
done, or that lets data from the network crash or take over the app: the TLS connection, the certificates and revocation
lists, and the reading of messages.

Not in scope: what a receiver does with a URL after the check, and media URLs that others on the network can read because
they use `http` (see the README).

## Supported versions

The latest release and the latest code on `main` get security fixes.
