"""direct_apps_policy.sh routes VPN-sensitive app domains (e.g. Zepto) over direct WAN."""
import unittest

from sandbox import Sandbox

ACCEPT = '-i br-lan -o tun0 -j ACCEPT'


class DirectAppsPolicyTests(unittest.TestCase):
    def setUp(self):
        self.box = Sandbox.fresh(self)
        self.v4_rules_file = self.box.state / 'iptables.rules'
        self.v6_rules_file = self.box.state / 'ip6tables.rules'
        self.ip_rules_file = self.box.state / 'ip.rules'

    def v6_rules(self, chain):
        prefix = 'filter %s ' % chain
        return [line[len(prefix):] for line in self.v6_rules_file.read_text().splitlines()
                if line.startswith(prefix)]

    def direct_app_v6_rules(self, chain):
        return [rule for rule in self.v6_rules(chain) if '--match-set direct_app_dns6' in rule]

    def move_accept_to_top(self):
        lines = [line for line in self.v6_rules_file.read_text().splitlines()
                 if line != 'filter FORWARD ' + ACCEPT]
        self.v6_rules_file.write_text('\n'.join(['filter FORWARD ' + ACCEPT] + lines) + '\n')

    def assert_rejects_above_accept(self):
        forward = self.v6_rules('FORWARD')
        rejects = [i for i, rule in enumerate(forward) if '--match-set direct_app_dns6' in rule]
        self.assertEqual(len(rejects), 2, forward)
        self.assertEqual(forward.count(ACCEPT), 1, forward)
        self.assertLess(max(rejects), forward.index(ACCEPT), forward)

    def test_enabled_by_default_installs_sets_rule_mangle_and_ipv6_rejects(self):
        result = self.box.run('direct_apps_policy.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        sets = (self.box.state / 'ipsets').read_text().splitlines()
        self.assertIn('direct_app_dns4', sets)
        self.assertIn('direct_app_dns6', sets)
        self.assertIn('720:\tfrom all fwmark 0x200000/0x200000 lookup 103', self.ip_rules_file.read_text())
        self.assertIn(
            'mangle PREROUTING -i br-lan -m set --match-set direct_app_dns4 dst -j MARK --set-xmark 0x200000/0x200000',
            self.v4_rules_file.read_text().splitlines(),
        )
        # Never mark router OUTPUT or reject router IPv6 OUTPUT (F43 / tun0 probe safety).
        self.assertNotIn('mangle OUTPUT -m set --match-set direct_app_dns4', self.v4_rules_file.read_text())
        self.assertEqual(self.direct_app_v6_rules('OUTPUT'), [])
        self.assert_rejects_above_accept()

    def test_mangle_rule_does_not_displace_game_session_policy(self):
        self.assertEqual(self.box.run('direct_apps_policy.sh').returncode, 0)
        prerouting = [line for line in self.v4_rules_file.read_text().splitlines()
                      if line.startswith('mangle PREROUTING ')]
        self.assertTrue(prerouting, prerouting)
        self.assertEqual(prerouting[0], 'mangle PREROUTING -j GAME_SESSION_POLICY', prerouting)

    def test_ipv6_rejects_move_back_above_lan_to_tun0_accept(self):
        self.assertEqual(self.box.run('direct_apps_policy.sh').returncode, 0)
        self.move_accept_to_top()
        result = self.box.run('direct_apps_policy.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_rejects_above_accept()
        self.assertIn('Direct-app IPv6 rejects reinstalled above the LAN to tun0 accept.', result.stdout)

    def test_second_run_is_idempotent(self):
        self.assertEqual(self.box.run('direct_apps_policy.sh').returncode, 0)
        v4_before = self.v4_rules_file.read_text()
        v6_before = self.v6_rules_file.read_text()
        ip_before = self.ip_rules_file.read_text()
        self.box.calls_file.write_text('')
        result = self.box.run('direct_apps_policy.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.v4_rules_file.read_text(), v4_before)
        self.assertEqual(self.v6_rules_file.read_text(), v6_before)
        self.assertEqual(self.ip_rules_file.read_text(), ip_before)
        self.assertEqual([c for c in self.box.calls()
                          if c.startswith(('iptables -A', 'iptables -I', 'iptables -D',
                                           'ip6tables -I', 'ip6tables -D', 'ip rule add', 'ip rule del'))], [])
        self.assertEqual(result.stdout, '')

    def test_check_dns_passes_with_complete_list_and_fails_on_drift(self):
        self.assertEqual(self.box.run('direct_apps_policy.sh', 'check-dns').returncode, 0)
        self.box.flag('direct_app_ipset_drift')
        self.assertEqual(self.box.run('direct_apps_policy.sh', 'check-dns').returncode, 1)

    def test_configure_dns_adds_zepto_domains_without_touching_google_entries(self):
        self.box.flag('google_ipset_present')
        result = self.box.run('direct_apps_policy.sh', 'configure-dns')
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.box.calls()
        self.assertIn('uci set dhcp.direct_apps=ipset', calls)
        self.assertIn('uci add_list dhcp.direct_apps.name=direct_app_dns4', calls)
        self.assertIn('uci add_list dhcp.direct_apps.name=direct_app_dns6', calls)
        for domain in ('zepto.co.in', 'zepto.com', 'zeptonow.com'):
            self.assertIn('uci add_list dhcp.direct_apps.domain=%s' % domain, calls)
        self.assertFalse(any('google_dns4' in c for c in calls if c.startswith('uci del_list')))

    def test_disabled_cleans_up_active_rules_sets_and_dns_entries_once(self):
        self.assertEqual(self.box.run('direct_apps_policy.sh').returncode, 0)
        self.box.calls_file.write_text('')
        result = self.box.run('direct_apps_policy.sh', DIRECT_APPS_WAN_POLICY='0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Direct-apps WAN policy disabled; removed active direct-WAN app rules.', result.stdout)
        self.assertNotIn('direct_app_dns4', self.v4_rules_file.read_text())
        self.assertNotIn('direct_app_dns6', self.v6_rules_file.read_text())
        self.assertNotIn('720:', self.ip_rules_file.read_text())
        sets = (self.box.state / 'ipsets').read_text().splitlines()
        self.assertNotIn('direct_app_dns4', sets)
        self.assertNotIn('direct_app_dns6', sets)
        # Second disabled run is silent.
        second = self.box.run('direct_apps_policy.sh', DIRECT_APPS_WAN_POLICY='0')
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(second.stdout, '')
        # Disabled check-dns flags leftover section, and configure-dns removes it.
        self.assertEqual(self.box.run('direct_apps_policy.sh', 'check-dns', DIRECT_APPS_WAN_POLICY='0').returncode, 1)
        self.box.calls_file.write_text('')
        self.assertEqual(self.box.run('direct_apps_policy.sh', 'configure-dns', DIRECT_APPS_WAN_POLICY='0').returncode, 0)
        self.assertIn('uci delete dhcp.direct_apps', self.box.calls())

    def test_ensure_network_repairs_dns_drift_and_ipv6_order_for_direct_apps(self):
        self.box.flag('direct_app_ipset_drift')
        self.move_accept_to_top()
        result = self.box.run('ensure_network.sh')
        self.assertEqual(result.returncode, 0, self.box.log('ensure'))
        log = self.box.log('ensure')
        self.assertIn('DNS configuration drift detected. Reapplying configure_dns.sh.', log)
        self.assert_rejects_above_accept()
        self.assertIn('Health check passed.', log)


if __name__ == '__main__':
    unittest.main()
