pipeline {
    agent none

    options {
        timestamps()
        disableConcurrentBuilds()
        buildDiscarder(logRotator(numToKeepStr: '30'))
    }

    parameters {
        string(name: 'AGENT_LABEL', defaultValue: 'office-189', description: 'Jenkins agent/role label (e.g. office-189 or office-release)')
        choice(name: 'TARGET', choices: ['corp', 'cos'], description: 'Publish target: corp (internal) or cos (public CDN)')
        choice(name: 'ACTION', choices: ['publish', 'stage', 'promote'], description: 'publish: stage + latest; stage: releases/ only; promote: resign & swap latest/')
        choice(name: 'CHANNEL', choices: ['auto', 'nightly', 'beta', 'release'], description: 'Release channel (auto detects from lzc-v* tag)')
        string(name: 'RELEASE_TAG', defaultValue: '', description: 'Forgejo release tag (e.g. lzc-v1.0.0-nightly.20261204)')
        string(name: 'VERSION', defaultValue: '', description: 'Version X.Y.Z (auto-detected from RELEASE_TAG/metadata if empty; required for promote)')
        string(name: 'PLATFORMS', defaultValue: 'all', description: 'all or comma-separated platforms (e.g. linux-x64,android-arm64)')
        string(name: 'ROLLOUT_PERCENT', defaultValue: '100', description: 'Rollout percentage 0..100')
        string(name: 'MIN_REQUIRED_VERSION', defaultValue: '', description: 'Optional minimum required version for mandatory update')
        booleanParam(name: 'CLEAR_MIN_REQUIRED_VERSION', defaultValue: false, description: 'Promote only: clear minRequiredVersion')
        string(name: 'NOTES_ZH', defaultValue: '', description: 'Optional Chinese release notes')
        string(name: 'NOTES_EN', defaultValue: '', description: 'Optional English release notes')
        booleanParam(name: 'DRY_RUN', defaultValue: false, description: 'Dry run without mutating target or refreshing CDN')
        string(name: 'LZC_CORP_SSH_DEST', defaultValue: '', description: 'Optional override for corp SSH dest (default: root@192.168.1.189)')
        string(name: 'LZC_CORP_SSH_PORT', defaultValue: '', description: 'Optional override for corp SSH port (default: 2022)')
        string(name: 'LZC_CORP_REMOTE_DIR', defaultValue: '', description: 'Optional override for corp remote dir (default: /mnt/dl/lzc-browser)')
    }

    environment {
        RELEASE_REPO_URL = 'http://kompiler.lan:3000/xxnuo/lzc-browser-release'
    }

    stages {
        stage('Sync Release Repo & Execute') {
            agent { label "${params.AGENT_LABEL ?: 'office-189'}" }
            steps {
                script {
                    if (params.ACTION != 'promote' && !(params.RELEASE_TAG?.trim())) {
                        echo "Parameters registered successfully. Please run 'Build with Parameters' and specify RELEASE_TAG."
                        return
                    }
                    if (params.ACTION == 'promote' && !(params.VERSION?.trim())) {
                        error "VERSION is required when ACTION=promote."
                    }

                    def creds = [
                        string(credentialsId: 'LZC_BROWSER_UPDATE_SIGNING_KEY', variable: 'LZC_BROWSER_UPDATE_SIGNING_KEY')
                    ]
                    if (params.TARGET == 'cos') {
                        creds << string(credentialsId: 'TESTFLIGHT_API_TOKEN', variable: 'TESTFLIGHT_API_TOKEN')
                    }

                    def extraEnv = []
                    if (params.LZC_CORP_SSH_DEST?.trim()) {
                        extraEnv << "LZC_CORP_SSH_DEST=${params.LZC_CORP_SSH_DEST.trim()}"
                    }
                    if (params.LZC_CORP_SSH_PORT?.trim()) {
                        extraEnv << "LZC_CORP_SSH_PORT=${params.LZC_CORP_SSH_PORT.trim()}"
                    }
                    if (params.LZC_CORP_REMOTE_DIR?.trim()) {
                        extraEnv << "LZC_CORP_REMOTE_DIR=${params.LZC_CORP_REMOTE_DIR.trim()}"
                    }

                    withCredentials(creds) {
                        withEnv(extraEnv) {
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
