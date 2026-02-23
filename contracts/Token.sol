// SPDX-License-Identifier: MIT
pragma solidity 0.7.0;

import "./IERC20.sol";
import "./IMintableToken.sol";
import "./IDividends.sol";
import "./SafeMath.sol";

contract Token is IERC20, IMintableToken, IDividends {
  // ------------------------------------------ //
  // ----- BEGIN: DO NOT EDIT THIS SECTION ---- //
  // ------------------------------------------ //
  using SafeMath for uint256;
  uint256 public totalSupply;
  uint256 public decimals = 18;
  string public name = "Test token";
  string public symbol = "TEST";
  mapping (address => uint256) public balanceOf;
  // ------------------------------------------ //
  // ----- END: DO NOT EDIT THIS SECTION ------ //
  // ------------------------------------------ //

  // [Security] ERC-20 required events — wallets, block explorers and DEXs depend on these
  event Transfer(address indexed from, address indexed to, uint256 value);
  event Approval(address indexed owner, address indexed spender, uint256 value);

  // ERC-20 allowances: owner => spender => amount
  mapping (address => mapping (address => uint256)) private _allowances;

  // Holder tracking: dynamic array + 1-based index mapping
  address[] private _holders;
  mapping (address => uint256) private _holderIndex; // 1-based index

  // Dividend balances
  mapping (address => uint256) private _dividends;

  // --- Internal holder management (swap-and-pop for O(1) removal) ---

  // [Gas] Accept newBalance as parameter — avoids a redundant SLOAD of balanceOf[account]
  function _addHolder(address account, uint256 newBalance) internal {
    if (_holderIndex[account] == 0 && newBalance > 0) {
      _holders.push(account);
      _holderIndex[account] = _holders.length; // 1-based
    }
  }

  // [Gas] Balance guard moved to callers — avoids a redundant SLOAD inside this function.
  //       Callers must only invoke _removeHolder when balanceOf[account] is already 0.
  function _removeHolder(address account) internal {
    if (_holderIndex[account] != 0) {
      uint256 idx     = _holderIndex[account]; // 1-based
      uint256 lastIdx = _holders.length;       // 1-based

      if (idx != lastIdx) {
        // Swap with last element
        address lastHolder = _holders[lastIdx - 1];
        _holders[idx - 1]          = lastHolder;
        _holderIndex[lastHolder]   = idx;
      }

      _holders.pop();
      delete _holderIndex[account];
    }
  }

  // ── IERC20 ────────────────────────────────────────────────────────────────

  function allowance(address owner, address spender) external view override returns (uint256) {
    return _allowances[owner][spender];
  }

  function transfer(address to, uint256 value) external override returns (bool) {
    // [Security] Prevent tokens from being permanently locked in the zero address
    require(to != address(0), "Transfer to zero address");

    // [Gas] Cache sender balance in memory — saves one SLOAD vs reading twice
    // [SafeMath] .sub() reverts on underflow — require() guard is redundant
    uint256 senderBalance = balanceOf[msg.sender];
    balanceOf[msg.sender] = senderBalance.sub(value, "Insufficient balance");
    balanceOf[to]         = balanceOf[to].add(value);

    // [Gas] Only call _removeHolder when balance actually hit zero
    if (balanceOf[msg.sender] == 0) {
      _removeHolder(msg.sender);
    }
    // [Gas] Pass updated balance so _addHolder does not re-read storage
    _addHolder(to, balanceOf[to]);

    emit Transfer(msg.sender, to, value);
    return true;
  }

  function approve(address spender, uint256 value) external override returns (bool) {
    _allowances[msg.sender][spender] = value;
    emit Approval(msg.sender, spender, value);
    return true;
  }

  function transferFrom(address from, address to, uint256 value) external override returns (bool) {
    // [Security] Prevent tokens from being permanently locked in the zero address
    require(to != address(0), "Transfer to zero address");

    // [Gas] Cache storage reads — avoids double SLOADs for balance and allowance
    // [SafeMath] .sub() reverts on underflow — require() guards are redundant
    uint256 fromBalance  = balanceOf[from];
    uint256 currentAllow = _allowances[from][msg.sender];

    // [ERC-20] Infinite approval: uint256.max means unlimited — do not deduct allowance
    if (currentAllow != type(uint256).max) {
      uint256 newAllow = currentAllow.sub(value, "Insufficient allowance");
      _allowances[from][msg.sender] = newAllow;
      emit Approval(from, msg.sender, newAllow);
    }

    balanceOf[from] = fromBalance.sub(value, "Insufficient balance");
    balanceOf[to]   = balanceOf[to].add(value);

    // [Gas] Only call _removeHolder when balance actually hit zero
    if (balanceOf[from] == 0) {
      _removeHolder(from);
    }
    // [Gas] Pass updated balance so _addHolder does not re-read storage
    _addHolder(to, balanceOf[to]);

    emit Transfer(from, to, value);
    return true;
  }

  // ── IMintableToken ────────────────────────────────────────────────────────

  function mint() external payable override {
    require(msg.value > 0, "Must send ETH to mint");

    // [Gas] Compute new balance once and reuse — avoids extra SLOAD in _addHolder
    uint256 newBalance     = balanceOf[msg.sender].add(msg.value);
    balanceOf[msg.sender]  = newBalance;
    totalSupply            = totalSupply.add(msg.value);

    _addHolder(msg.sender, newBalance);

    // [ERC-20] Minting convention: Transfer event from address(0)
    emit Transfer(address(0), msg.sender, msg.value);
  }

  function burn(address payable dest) external override {
    // [Security] Prevent ETH being permanently destroyed to the zero address
    require(dest != address(0), "Burn to zero address");

    uint256 amount = balanceOf[msg.sender];
    require(amount > 0, "No tokens to burn");

    balanceOf[msg.sender] = 0;
    totalSupply            = totalSupply.sub(amount);

    _removeHolder(msg.sender);

    // [ERC-20] Burning convention: Transfer event to address(0)
    emit Transfer(msg.sender, address(0), amount);

    // [Security] Use .call instead of .transfer — .transfer forwards only 2300 gas
    //            and permanently breaks for contract wallets (Gnosis Safe, AA wallets)
    (bool success, ) = dest.call{value: amount}("");
    require(success, "ETH transfer failed");
  }

  // ── IDividends ────────────────────────────────────────────────────────────

  function getNumTokenHolders() external view override returns (uint256) {
    return _holders.length;
  }

  function getTokenHolder(uint256 index) external view override returns (address) {
    if (index == 0 || index > _holders.length) {
      return address(0);
    }
    return _holders[index - 1]; // convert 1-based to 0-based
  }

  function recordDividend() external payable override {
    require(msg.value > 0, "Must send ETH for dividend");
    // [Security] Prevent ETH being permanently locked when there are no holders to receive it
    require(_holders.length > 0, "No token holders");

    // [Gas] Cache both array length and totalSupply in memory —
    //       avoids 2 extra SLOADs per loop iteration
    uint256 len    = _holders.length;
    uint256 supply = totalSupply;

    for (uint256 i = 0; i < len; i++) {
      address holder = _holders[i];
      uint256 share  = msg.value.mul(balanceOf[holder]).div(supply);
      // [Gas] Skip SSTORE entirely when share rounds down to zero (dust amounts)
      if (share > 0) {
        _dividends[holder] = _dividends[holder].add(share);
      }
    }
  }

  function getWithdrawableDividend(address payee) external view override returns (uint256) {
    return _dividends[payee];
  }

  function withdrawDividend(address payable dest) external override {
    uint256 amount = _dividends[msg.sender];
    require(amount > 0, "No dividends to withdraw");

    // [Security] Zero-out BEFORE external call — prevents re-entrancy attack
    _dividends[msg.sender] = 0;

    // [Security] Use .call instead of .transfer — prevents DoS on contract wallets
    (bool success, ) = dest.call{value: amount}("");
    require(success, "ETH transfer failed");
  }
}