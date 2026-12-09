#!/usr/bin/env python3
"""Retired task handoff endpoint for existing scheduled callers."""
import argparse
import json


def work(root, action, request_id=None, message_id=None):
    return None if action == 'next' else {'status': 'disabled'}


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--root')
    parser.add_argument('action', choices=['next', 'claim', 'finish'])
    parser.add_argument('--id')
    parser.add_argument('--message-id')
    options = parser.parse_args()
    print(json.dumps(work(options.root, options.action, options.id, options.message_id)))
