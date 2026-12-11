pipeline {
    agent none

    options {
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '30'))
    }

    parameters {
        choice(
            name: 'TARGET',
            choices: ['内网测试 (corp)', '公网正式 (cos)'],
            description: '发布目标：内网测试 (http://dl.corp.linakesi.cn/lzc-browser) 或公网正式 (https://dl.lazycat.cloud/lzc-browser)'
        )
        choice(
            name: 'CHANNEL',
            choices: ['nightly', 'beta', 'release'],
            description: '发布渠道（若手动填写了指定 Tag，则自动以 Tag 中的渠道为准）'
        )
        choice(
            name: 'ACTION',
            choices: [
                '完整发布 (上传包并立即生效)',
                '调整灰度或回滚 (仅切更新指针)',
                '仅上传暂存 (不对外生效)',
                '清理测试渠道 (仅 nightly/beta)'
            ],
            description: 'publish: 传包并生效；promote: 仅改灰度/强更或回滚指针；stage: 仅传包不对外生效；purge: 清理指定测试渠道 (仅允许 nightly/beta，严禁清理 release)'
        )
        choice(
            name: 'VERSION_SELECT',
            choices: [
                '最新版 (自动拉取该渠道最新 Release)',
                '上一版 (回滚到上一个已发布版本)'
            ],
            description: '当下方「指定 Tag」留空时自动从 Forgejo 拉取对应版本'
        )
        string(
            name: 'ROLLOUT_PERCENT',
            defaultValue: '100',
            description: '灰度比例 0..100（100=全量推送；0=仅手动检查更新可测/线上止血；10/50=按比例放量）'
        )
        string(
            name: 'RELEASE_TAG',
            defaultValue: '',
            description: '指定 Tag（可选，留空则按上方版本选择自动获取；例：lzc-v1.0.0-nightly.20261204）'
        )
        booleanParam(
            name: 'DRY_RUN',
            defaultValue: false,
            description: '仅预演（不写入服务器，也不刷新 CDN）'
        )
    }

    environment {
        AGENT_LABEL      = 'office-189'
        RELEASE_REPO_URL = 'http://kompiler.lan:3000/xxnuo/lzc-browser-release'
    }

    stages {
        stage('Sync Release Repo & Execute') {
            agent { label "${env.AGENT_LABEL}" }
            steps {
                script {
                    def target = params.TARGET.contains('(cos)') ? 'cos' : 'corp'
                    def action = 'publish'
                    if (params.ACTION.contains('灰度') || params.ACTION.contains('回滚') || params.ACTION.contains('promote')) {
                        action = 'promote'
                    } else if (params.ACTION.contains('暂存') || params.ACTION.contains('stage')) {
                        action = 'stage'
                    } else if (params.ACTION.contains('清理') || params.ACTION.contains('purge')) {
                        action = 'purge'
                    }
                    def versionSelect = (params.VERSION_SELECT.contains('上一版') || params.VERSION_SELECT.contains('prev')) ? 'prev' : 'latest'
                    def rawTag = (params.RELEASE_TAG ?: '').trim()
                    def channel = (action == 'purge') ? params.CHANNEL : (rawTag ? 'auto' : params.CHANNEL)
                    def rollout = (params.ROLLOUT_PERCENT ?: '100').trim()

                    def creds = [
                        string(credentialsId: 'LZC_BROWSER_UPDATE_SIGNING_KEY', variable: 'LZC_BROWSER_UPDATE_SIGNING_KEY')
                    ]
                    if (target == 'cos') {
                        creds << string(credentialsId: 'TESTFLIGHT_API_TOKEN', variable: 'TESTFLIGHT_API_TOKEN')
                    }

                    withCredentials(creds) {
                        withEnv([
                            "TARGET=${target}",
                            "ACTION=${action}",
                            "CHANNEL=${channel}",
                            "VERSION_SELECT=${versionSelect}",
                            "RELEASE_TAG=${rawTag}",
                            "ROLLOUT_PERCENT=${rollout}",
                            "DRY_RUN=${params.DRY_RUN}"
                        ]) {
                            sh '''#!/usr/bin/env bash
set -euo pipefail
REPO_DIR="${WORKSPACE}/lzc-browser-release"
if [[ -d "${REPO_DIR}/.git" ]]; then
  git -C "${REPO_DIR}" remote set-url origin "${RELEASE_REPO_URL}.git"
  git -C "${REPO_DIR}" fetch --depth 1 origin main
  git -C "${REPO_DIR}" checkout -B main FETCH_HEAD
  git -C "${REPO_DIR}" clean -fdx
else
  rm -rf "${REPO_DIR}"
  git clone --depth 1 --branch main "${RELEASE_REPO_URL}.git" "${REPO_DIR}"
fi
cd "${REPO_DIR}"
exec ./scripts/ci-release.sh
'''
                        }
                    }
                }
            }
        }
    }
}
