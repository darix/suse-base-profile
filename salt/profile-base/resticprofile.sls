#!py
#
# suse-base-profile
#
# Copyright (C) 2025   darix
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#


import os.path
from salt.exceptions import SaltConfigurationError, SaltRenderError

def is_local_repository(section_data):
  return 'repository' in section_data and (section_data['repository'].startswith('/') or section_data['repository'].startswith('local:/'))

# TODO: this should have a check if we have all parameters to actually schedule the job
def has_schedule(section_data):
  if 'backup' in section_data and 'schedule' in section_data['backup']:
    return True
  elif 'inherit' in section_data:
    return has_schedule(__pillar__['resticprofile']['config'][section_data['inherit']])
  else:
    return False

def requires_for_key_section_for_profile(section_name, section_data):
  if 'password-file' in section_data:
    return f'resticprofile_generate_key_{section_name}'
  elif 'inherit' in section_data:
    return requires_for_key_section_for_profile(section_data['inherit'], __pillar__['resticprofile']['config'][section_data['inherit']])
  else:
    raise SaltConfigurationError(f'Can not find password-file for section "{section_name}"')

def run():
  config={}

  config_format = __salt__['pillar.get']( 'resticprofile:config_format', "yaml")

  if not(config_format in ['yaml', 'toml', 'json']):
    raise SaltRenderError(f"The format {config_format} is not valid! only json/toml/yaml are allowed.")

  config_filename = f'/etc/resticprofile/profiles.{config_format}'

  if 'resticprofile' in __pillar__:

    scheduled_profiles      = __pillar__['resticprofile'].get('scheduled_profiles', [])
    initial_backup_profiles = __pillar__['resticprofile'].get('initial_backup_profiles', [])

    key_size = __pillar__['resticprofile'].get('key_size', 4096)

    pkgs = ['resticprofile', 'rclone']
    if 'SUSE' == __grains__['os']:
      pkgs.append('resticprofile-helpers')

      if 'config' in __pillar__['resticprofile'] and 'zypp' in __pillar__['resticprofile']['config']:
        pkgs.append('resticprofile-zypp-plugin')

    config['resticprofile_packages'] = {
      'pkg.installed': [
        {'pkgs': pkgs }
      ]
    }
    requires = ['resticprofile_packages']

    if 'config' in __pillar__['resticprofile']:
      config['resticprofile_config'] = {
        'file.serialize': [
          {'name': config_filename},
          {'user': 'root'},
          {'group': 'root'},
          {'mode': '0600'},
          {'require': ['resticprofile_packages'] },
          {'dataset': __pillar__['resticprofile']['config']},
          {'serializer': config_format},
          {'serializer_opts': [{'indent': 2}]}
        ]
      }
      requires.append('resticprofile_config')

    if "templates" in __pillar__['resticprofile']:
      names_data = []
      for template_name, template_data in __pillar__['resticprofile']['templates'].items():
        template_filename = f"/etc/resticprofile/{template_name}"

        names_data.append({
          template_filename: [{'contents': template_data}]
        })
      config['resticprofile_templates'] = {
        'file.managed': [
          {'name': config_filename},
          {'user': 'root'},
          {'group': 'root'},
          {'mode': '0600'},
          {'require': ['resticprofile_packages'] },
          {'names': names_data},
        ]
      }
      requires.append('resticprofile_templates')

    if "credentials" in __pillar__['resticprofile']:
      minio_client_data = [
        '{',
        '  "version": "10",',
        '  "aliases": {',
      ]

      credentials_pillar = __salt__['pillar.get']('resticprofile:credentials', {})
      credentials_count  = len(credentials_pillar)
      i=0

      for credential_alias, credential_settings in credentials_pillar.items():
        i += 1

        # Yes this is stupid.
        # Yes you will want to rewrite it
        #
        # But only do it if you can preserve the order. That version thing has to be on top and the serializer puts it at the bottom
        #
        if credential_settings['type'] == 'garage':
          cred_url       = credential_settings['url']
          cred_accessKey = credential_settings['key_id']
          cred_secretKey = credential_settings['secret_key']

          minio_client_data.append(f'    "{credential_alias}": {{')
          minio_client_data.append(f'        "url":"{cred_url}",')
          minio_client_data.append(f'        "api":"s3v4",')
          minio_client_data.append(f'        "path":"auto",')
          minio_client_data.append(f'        "accessKey":"{cred_accessKey}",')
          minio_client_data.append(f'        "secretKey":"{cred_secretKey}"')
          if i < credentials_count:
            minio_client_data.append('    },')
          else:
            minio_client_data.append('    }')

      minio_client_data.append('  }')
      minio_client_data.append('}')


      config['resticprofile_minio_config'] = {
        'file.managed': [
          {'name': "/etc/resticprofile/minio-client.json"},
          {'user': 'root'},
          {'group': 'root'},
          {'mode': '0600'},
          {'require': ['resticprofile_packages'] },
          {'contents': minio_client_data},

        ]
      }
      requires.append('resticprofile_minio_config')

      for section_name, section_data in __pillar__['resticprofile']['config'].items():
        if section_name in ('global', 'groups'):
          continue
        cmdrun_genkey          = requires_for_key_section_for_profile(section_name, section_data)
        cmdrun_init_repository = f'resticprofile_init_repository_{section_name}'
        cmdrun_initial_backup  = f'resticprofile_initial_backup_{section_name}'
        cmdrun_schedule        = f'resticprofile_schedule_{section_name}'
        cmdrun_unschedule      = f'resticprofile_unschedule_{section_name}'

        if 'password-file' in section_data:
          password_file = section_data['password-file']
          requires = ['resticprofile_config']

          if 'password' in section_data:
              config[cmdrun_genkey] = {
                'file.managed': [
                  {'name': password_file},
                  {'content': section_data['password']},
                  {'user': 'root'},
                  {'group': 'root'},
                  {'mode': '0600'},
                  {'require': requires },
                ]
              }
          else:
              config[cmdrun_genkey] = {
                'cmd.run': [
                  {'name': f'resticprofile generate --random-key {key_size} > {password_file}'},
                  {'creates': password_file},
                  {'runas': 'root'},
                  {'umask': '077'},
                  {'require': requires },
                ]
              }

        if is_local_repository(section_data):

          repository = section_data['repository']
          if repository.startswith('local:'):
            repository = repository[6:]

          requires = [cmdrun_genkey]

          config[cmdrun_init_repository] = {
            'cmd.run': [
              {'name': f'resticprofile {section_name}.init'},
              {'creates': f'{repository}/config' },
              {'runas': 'root'},
              {'umask': '077'},
              {'require': requires },
            ]
          }

        if section_name in scheduled_profiles and has_schedule(section_data):
          requires = [cmdrun_genkey]

          created_units = [
            f'/etc/systemd/system/resticprofile-backup@profile-{section_name}.timer',
            f'/etc/systemd/system/resticprofile-backup@profile-{section_name}.service',
          ]

          if is_local_repository(section_data):
            requires = [cmdrun_init_repository]

          if os.path.exists(created_units[0]) or os.path.exists(created_units[1]):
            config[cmdrun_unschedule] = {
              'cmd.run': [
                {'name': f'resticprofile {section_name}.unschedule'},
                {'runas': 'root'},
                {'umask': '022'},
                {'require': requires },
                {'onchanges': ['resticprofile_config']}
              ]
          }

          config[cmdrun_schedule] = {
            'cmd.run': [
              {'name': f'resticprofile {section_name}.schedule'},
              {'creates': created_units},
              {'runas': 'root'},
              {'umask': '022'},
              {'require': requires },
              {'onchanges': ['resticprofile_config']}
            ]
          }
        # TODO: does not work as expected - it always runs the backup
        # if section_name in initial_backup_profiles:
        #   requires = [cmdrun_genkey]

        #   if is_local_repository(section_data):
        #     requires = [cmdrun_init_repository]

        #   config[cmdrun_initial_backup] = {
        #     'cmd.run': [
        #       {'name': f'resticprofile {section_name}.backup'},
        #       {'runas': 'root'},
        #       {'umask': '077'},
        #       {'require': requires },
        #     ]
        #   }

  return config
