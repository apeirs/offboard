// SPDX-License-Identifier: LGPL-3.0-only
// Makes forge compile the real Safe contracts with solc 0.7.6. Tests deploy them by artifact name.
pragma solidity 0.7.6;

import {GnosisSafe} from "safe-v1.3.0/GnosisSafe.sol";
import {GnosisSafeProxy} from "safe-v1.3.0/proxies/GnosisSafeProxy.sol";
import {Safe} from "safe-v1.4.1/Safe.sol";
import {SafeProxy} from "safe-v1.4.1/proxies/SafeProxy.sol";
